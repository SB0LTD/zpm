//! SQL/JSON path language (Layer 0, B11 json-agg lane), after PostgreSQL's
//! jsonpath_scan.l / jsonpath_gram.y (parsing), jsonpath.c (canonical
//! output) and jsonpath_exec.c (evaluation over JSONB).
//!
//! A jsonpath value is kept as its canonical text (jsonpath_out of the
//! parsed path) in a text cell; evaluation parses it again into a bounded
//! node pool (Config.jsonpath_nodes; more is StatementTooComplex, 54001).
//! Input errors are 42601 (Syntax), as PostgreSQL's jsonpath_in reports.
//!
//! Language: lax (default) and strict modes; `$`, `@` (filters only),
//! `$name` variables, `last` (array subscripts only), string / numeric /
//! true / false / null literals; accessors `.key`, `."key"`, `.*`, `[*]`,
//! `[i, j to k]`, `.**{m to n}`, `?(predicate)` and the item methods
//! type(), size(), double(), ceiling(), floor(), abs(), number(),
//! string(), boolean(), integer(), bigint() and decimal(p, s); arithmetic
//! + - * / % and unary +/-; predicates == != <> < <= > >=, && || !,
//! exists(), (...) is unknown and starts with, keyvalue(), like_regex and
//! the datetime methods datetime([template]), date(), time([p]),
//! time_tz([p]), timestamp([p]) and timestamp_tz([p]) (wave 5: typed
//! datetime items compared as PostgreSQL's compareDatetime does, shown as
//! XSD strings; conversions needing the session zone only in *_tz).
//!
//! Evaluation streams items depth-first into a sink, as jsonpath_exec.c
//! does with its found lists: lax mode unwraps arrays for member
//! accessors, filters, methods and operands, wraps scalars for array
//! accessors and ignores structural errors; strict mode raises them
//! (22039, 2203A, 2203C, 22033). Predicate operands and computed values
//! use a bounded item stack (Config.jsonpath_items, ProgramLimitExceeded
//! 54000) and one scratch JSONB buffer, both released in stack order. The
//! scratch buffers live at the top of the statement value region while an
//! evaluation runs (value-heap lane: documents, items and computed values
//! longer than a cell), else in a cell (TextCapacity 54000 beyond).
//! Recursion follows the parsed path and the
//! document's nesting (both bounded) and polls the execution control at
//! every step.
const std = @import("std");
const types = @import("types.sig");
const numeric = @import("numeric.sig");
const jsonb = @import("jsonb.sig");
const value_module = @import("value.sig");
const float_text = @import("float_text.sig");
const expr_module = @import("expr.sig");
const regex = @import("regex.sig");
const temporal = @import("temporal.sig");
const time_of_day = @import("time_of_day.sig");
const formats = @import("functions_format.sig");
const Error = types.Error;

pub const none: u16 = 0xffff;
/// `last` as an .** bound.
pub const last_level: u32 = 0xffffffff;
/// Parser nesting limit (parentheses, operators); deeper is 54001.
pub const max_depth: usize = 64;

pub const Kind = enum(u8) { root, current, last, variable, null_value, true_value, false_value, number, string,
    key, any_key, any_array, index_array, subscript, any, filter, method,
    add, sub, mul, div, mod, plus, minus,
    eq, ne, lt, le, gt, ge, and_op, or_op, not_op, is_unknown, exists, starts_with, like_regex };

pub const Method = enum(u8) { type, size, double, ceiling, floor, abs, keyvalue, bigint, boolean, date, decimal, integer, number, string, time, time_tz, timestamp, timestamp_tz, datetime };

const method_names = [_][]const u8{ "type", "size", "double", "ceiling", "floor", "abs", "keyvalue", "bigint", "boolean", "date", "decimal", "integer", "number", "string", "time", "time_tz", "timestamp", "timestamp_tz", "datetime" };

/// One parsed path item. `next` chains accessors; `a`/`b` are operands
/// (subscript: from/to; method: decimal/time arguments); `sibling` links
/// subscripts; `data`/`len` locate literal bytes (decoded strings, keys,
/// variable names, number text, regex pattern) in Path.data.
pub const Node = struct {
    kind: Kind = .root,
    method: Method = .type,
    next: u16 = none,
    a: u16 = none,
    b: u16 = none,
    sibling: u16 = none,
    data: u32 = 0,
    len: u32 = 0,
    /// like_regex flags (bits i s m x q); .** bounds.
    flags: u8 = 0,
    first: u32 = 0,
    last: u32 = 0,
};

fn predicateKind(kind: Kind) bool {
    return switch (kind) {
        .eq, .ne, .lt, .le, .gt, .ge, .and_op, .or_op, .not_op, .is_unknown, .exists, .starts_with, .like_regex => true,
        else => false,
    };
}

/// jsonpath.c operationPriority.
fn priority(kind: Kind) u8 {
    return switch (kind) {
        .or_op => 0,
        .and_op => 1,
        .eq, .ne, .lt, .gt, .le, .ge, .starts_with => 2,
        .add, .sub => 3,
        .mul, .div, .mod => 4,
        .plus, .minus => 5,
        else => 6,
    };
}

fn operatorName(kind: Kind) []const u8 {
    return switch (kind) {
        .and_op => "&&",
        .or_op => "||",
        .eq => "==",
        .ne => "!=",
        .lt => "<",
        .gt => ">",
        .le => "<=",
        .ge => ">=",
        .add => "+",
        .sub => "-",
        .mul => "*",
        .div => "/",
        .mod => "%",
        .starts_with => "starts with",
        else => "",
    };
}

// ---- lexer ------------------------------------------------------------------

const Tok = enum { end, dollar, variable, at, dot, star, any, lbracket, rbracket, lparen, rparen, lbrace, rbrace, comma, question, plus, minus, slash, percent, eq, ne, lt, le, gt, ge, and_op, or_op, not_op, string, number, ident };

const Token = struct { tok: Tok = .end, start: usize = 0, end: usize = 0 };

fn special(c: u8) bool {
    return switch (c) {
        '?', '%', '$', '.', '[', ']', '{', '}', '(', ')', '|', '&', '!', '=', '<', '>', '@', '#', ',', '*', ':', '-', '+', '/', '\\', '"', ' ', '\t', '\n', '\r', 0x0c => true,
        else => false,
    };
}

fn hasBackslash(text: []const u8) bool {
    for (text) |c| if (c == '\\') return true;
    return false;
}

fn digit(c: u8) bool {
    return c >= '0' and c <= '9';
}

fn hexValue(c: u8) ?u21 {
    if (c >= '0' and c <= '9') return c - '0';
    if (c >= 'a' and c <= 'f') return c - 'a' + 10;
    if (c >= 'A' and c <= 'F') return c - 'A' + 10;
    return null;
}

fn lower(c: u8) u8 {
    return if (c >= 'A' and c <= 'Z') c + 32 else c;
}

/// Case-insensitive keyword match (true/false/null must be lower case).
fn keyword(text: []const u8, word: []const u8) bool {
    if (text.len != word.len) return false;
    for (text, word) |a, b| if (lower(a) != b) return false;
    return true;
}

/// A jsonpath input error as PostgreSQL reports it: the message and the
/// scanner's yytext (`text[start..end]`, or the end of input).
/// jspIsMutable's SQL/JSON datatype status of an item.
pub const DatetimeStatus = enum { non_datetime, unknown, zoned, non_zoned };

/// A PASSING variable and the datetime status of its type.
pub const MutableVar = struct { name: []const u8, status: DatetimeStatus };

const MutableContext = struct {
    vars: []const MutableVar,
    current: DatetimeStatus = .non_datetime,
    lax: bool,
    mutable: bool = false,
};

pub const Failure = struct {
    pub const Message = enum { syntax, trailing_junk, invalid_numeric, last_outside, current_at_root, flag, xquery_flag, empty, unterminated_string, unexpected_backslash, invalid_unicode, invalid_hex, unsupported_unicode, unexpected_comment_end, surrogate_high, surrogate_low };
    message: Message = .syntax,
    start: usize = 0,
    end: usize = 0,
    at_end: bool = true,
    /// The flag character (Unrecognized flag character).
    flag: u8 = 0,
};

/// The flex rule a jsonpath token starting with a digit (or `.digit`)
/// matches (jsonpath_scan.l: longest match, the earlier rule on a tie).
const NumberRule = enum { number, realfail, junk, other };

fn blankByte(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0c;
}

fn otherByte(c: u8) bool {
    return !special(c);
}

/// End of `digit(_?digit)*` from `at` (`at` itself when no digit).
fn digitsEnd(text: []const u8, at: usize) usize {
    if (at >= text.len or !digit(text[at])) return at;
    var end = at + 1;
    while (true) {
        if (end < text.len and digit(text[end])) {
            end += 1;
        } else if (end + 1 < text.len and text[end] == '_' and digit(text[end + 1])) {
            end += 2;
        } else break;
    }
    return end;
}

fn scanNumberRule(text: []const u8, start: usize) struct { rule: NumberRule, end: usize } {
    var best: usize = 0;
    var rule: NumberRule = .other;
    var rank_best: usize = 99;
    const Offer = struct {
        fn offer(best_end: *usize, best_rule: *NumberRule, best_priority: *usize, end: usize, which: NumberRule, rank: usize) void {
            if (end > best_end.* or (end == best_end.* and rank < best_priority.*)) {
                best_end.* = end;
                best_rule.* = which;
                best_priority.* = rank;
            }
        }
    };
    // decinteger: 0 | [1-9](_?digit)*
    var integer_end: ?usize = null;
    if (start < text.len and text[start] == '0') {
        integer_end = start + 1;
    } else if (start < text.len and digit(text[start])) integer_end = digitsEnd(text, start);
    // decimal: decinteger . decdigits? | . decdigits
    var decimal_end: ?usize = null;
    if (integer_end) |e| {
        if (e < text.len and text[e] == '.') decimal_end = digitsEnd(text, e + 1);
    } else if (start < text.len and text[start] == '.' and start + 1 < text.len and digit(text[start + 1])) decimal_end = digitsEnd(text, start + 1);
    // real / realfail: (decinteger | decimal) [Ee] [-+]? decdigits
    var real_end: ?usize = null;
    if (decimal_end orelse integer_end) |base| {
        if (base < text.len and lower(text[base]) == 'e') {
            var at = base + 1;
            const signed = at < text.len and (text[at] == '+' or text[at] == '-');
            if (signed) at += 1;
            if (at < text.len and digit(text[at])) {
                real_end = digitsEnd(text, at);
            } else if (signed) Offer.offer(&best, &rule, &rank_best, at, .realfail, 6);
        }
    }
    if (real_end) |e| Offer.offer(&best, &rule, &rank_best, e, .number, 0);
    if (decimal_end) |e| Offer.offer(&best, &rule, &rank_best, e, .number, 1);
    if (integer_end) |e| Offer.offer(&best, &rule, &rank_best, e, .number, 2);
    // 0x / 0o / 0b integers: no underscore right after the prefix.
    if (start + 2 < text.len and text[start] == '0') {
        const base: u21 = switch (lower(text[start + 1])) {
            'x' => 16,
            'o' => 8,
            'b' => 2,
            else => 0,
        };
        if (base != 0) {
            const Radix = struct {
                fn ok(c: u8, b: u21) bool {
                    const v = hexValue(c) orelse return false;
                    return v < b;
                }
            };
            var at = start + 2;
            if (Radix.ok(text[at], base)) {
                at += 1;
                while (true) {
                    if (at < text.len and Radix.ok(text[at], base)) {
                        at += 1;
                    } else if (at + 1 < text.len and text[at] == '_' and Radix.ok(text[at + 1], base)) {
                        at += 2;
                    } else break;
                }
                Offer.offer(&best, &rule, &rank_best, at, .number, 3);
            }
        }
    }
    // {decinteger,decimal,real}{other}: trailing junk.
    if (integer_end) |e| if (e < text.len and otherByte(text[e])) Offer.offer(&best, &rule, &rank_best, e + 1, .junk, 7);
    if (decimal_end) |e| if (e < text.len and otherByte(text[e])) Offer.offer(&best, &rule, &rank_best, e + 1, .junk, 8);
    if (real_end) |e| if (e < text.len and otherByte(text[e])) Offer.offer(&best, &rule, &rank_best, e + 1, .junk, 9);
    // {other}+: a non-quoted string.
    var other_end = start;
    while (other_end < text.len and otherByte(text[other_end])) other_end += 1;
    Offer.offer(&best, &rule, &rank_best, other_end, .other, 10);
    return .{ .rule = rule, .end = best };
}

pub fn Path(comptime node_capacity: usize, comptime data_capacity: usize) type {
    if (node_capacity == 0 or node_capacity >= none) @compileError("jsonpath_nodes must be 1..65534");
    return struct {
        const Self = @This();
        nodes: [node_capacity]Node = undefined,
        len: usize = 0,
        data: [data_capacity]u8 = undefined,
        data_len: usize = 0,
        root: u16 = none,
        lax: bool = true,
        /// Why the last parse failed (jsonpath_errors.sig reports it).
        failure: Failure = .{},

        pub fn bytes(self: *const Self, node: *const Node) []const u8 {
            return self.data[node.data..][0..node.len];
        }

        /// jspIsMutable: whether the path's result depends on the session
        /// time zone (a datetime conversion, or a comparison of datetime
        /// values whose zone status differs or is unknown). `vars`: the
        /// PASSING variables' datetime status.
        pub fn isMutable(self: *const Self, vars: []const MutableVar) bool {
            var cxt: MutableContext = .{ .vars = vars, .lax = self.lax };
            _ = self.mutableWalk(self.root, &cxt, 0);
            return cxt.mutable;
        }

        /// Whether evaluating the path may send anytime_typmod_check's
        /// WARNING: a .time / .time_tz / .timestamp / .timestamp_tz
        /// precision above 6 (or one too large to read).
        pub fn warnsPrecision(self: *const Self) bool {
            for (self.nodes[0..self.len]) |*n| {
                if (n.kind != .method or n.a == none or n.a >= self.len) continue;
                switch (n.method) {
                    .time, .time_tz, .timestamp, .timestamp_tz => {},
                    else => continue,
                }
                const requested = std.fmt.parseInt(i64, self.bytes(&self.nodes[n.a]), 10) catch return true;
                if (requested > 6) return true;
            }
            return false;
        }

        fn mutableWalk(self: *const Self, start: u16, cxt: *MutableContext, depth: usize) DatetimeStatus {
            var status: DatetimeStatus = .non_datetime;
            if (depth > max_depth * 4) {
                cxt.mutable = true;
                return status;
            }
            var id = start;
            while (id != none and id < self.len and !cxt.mutable) : (id = self.nodes[id].next) {
                const n = &self.nodes[id];
                switch (n.kind) {
                    .root, .null_value, .true_value, .false_value, .number, .string => {},
                    .current => status = cxt.current,
                    .filter => {
                        const previous = cxt.current;
                        cxt.current = status;
                        _ = self.mutableWalk(n.a, cxt, depth + 1);
                        cxt.current = previous;
                    },
                    .variable => {
                        status = .non_datetime;
                        const name = self.bytes(n);
                        for (cxt.vars) |variable| if (std.mem.eql(u8, variable.name, name)) {
                            status = variable.status;
                            break;
                        };
                    },
                    .eq, .ne, .lt, .le, .gt, .ge => {
                        const left = self.mutableWalk(n.a, cxt, depth + 1);
                        const right = self.mutableWalk(n.b, cxt, depth + 1);
                        if (left != .non_datetime and right != .non_datetime and (left == .unknown or right == .unknown or left != right)) cxt.mutable = true;
                    },
                    .not_op, .is_unknown, .exists, .plus, .minus, .like_regex => _ = self.mutableWalk(n.a, cxt, depth + 1),
                    .and_op, .or_op, .add, .sub, .mul, .div, .mod, .starts_with => {
                        _ = self.mutableWalk(n.a, cxt, depth + 1);
                        _ = self.mutableWalk(n.b, cxt, depth + 1);
                    },
                    .index_array => {
                        var subscript = n.a;
                        while (subscript != none and subscript < self.len) : (subscript = self.nodes[subscript].sibling) {
                            const range = &self.nodes[subscript];
                            if (range.b != none) _ = self.mutableWalk(range.b, cxt, depth + 1);
                            _ = self.mutableWalk(range.a, cxt, depth + 1);
                        }
                        if (!cxt.lax) status = .non_datetime;
                    },
                    .any_array => if (!cxt.lax) {
                        status = .non_datetime;
                    },
                    .any => if (n.first > 0) {
                        status = .non_datetime;
                    },
                    .method => switch (n.method) {
                        .datetime => if (n.a != none and n.a < self.len) {
                            const template = &self.nodes[n.a];
                            status = if (template.kind != .string) .non_datetime else if (formats.templateHasZone(self.bytes(template))) .zoned else .non_zoned;
                        } else {
                            status = .unknown;
                        },
                        .time, .date, .timestamp, .time_tz, .timestamp_tz => {
                            status = .non_zoned;
                            cxt.mutable = true;
                        },
                        else => status = .non_datetime,
                    },
                    .key, .any_key, .subscript, .last => status = .non_datetime,
                }
            }
            return status;
        }

        fn add(self: *Self, node: Node) Error!u16 {
            if (self.len == node_capacity) return error.StatementTooComplex;
            self.nodes[self.len] = node;
            self.len += 1;
            return @intCast(self.len - 1);
        }

        fn store(self: *Self, value: []const u8) Error!u32 {
            if (value.len > data_capacity - self.data_len) return error.TextCapacity;
            @memcpy(self.data[self.data_len..][0..value.len], value);
            self.data_len += value.len;
            return @intCast(self.data_len - value.len);
        }

        fn storeByte(self: *Self, value: u8) Error!void {
            if (self.data_len == data_capacity) return error.TextCapacity;
            self.data[self.data_len] = value;
            self.data_len += 1;
        }

        fn storeCode(self: *Self, code: u21) Error!void {
            if (code == 0) return error.UntranslatableCharacter;
            if (code < 0x80) return self.storeByte(@intCast(code));
            if (code < 0x800) {
                try self.storeByte(@intCast(0xc0 | (code >> 6)));
                return self.storeByte(@intCast(0x80 | (code & 0x3f)));
            }
            if (code < 0x10000) {
                try self.storeByte(@intCast(0xe0 | (code >> 12)));
                try self.storeByte(@intCast(0x80 | ((code >> 6) & 0x3f)));
                return self.storeByte(@intCast(0x80 | (code & 0x3f)));
            }
            try self.storeByte(@intCast(0xf0 | (code >> 18)));
            try self.storeByte(@intCast(0x80 | ((code >> 12) & 0x3f)));
            try self.storeByte(@intCast(0x80 | ((code >> 6) & 0x3f)));
            return self.storeByte(@intCast(0x80 | (code & 0x3f)));
        }

        // ---- parsing --------------------------------------------------------

        const Parser = struct {
            path: *Self,
            text: []const u8,
            at: usize = 0,
            current: Token = .{},
            depth: usize = 0,
            filters: usize = 0,
            subscripts: usize = 0,
            control: ?*types.ExecutionControl = null,
            failure: Failure = .{},
            failed: bool = false,
            /// LAST / @ misplaced: reported once the input parsed
            /// (flattenJsonPathParseItem).
            pending: ?Failure.Message = null,

            fn skip(self: *Parser) void {
                while (self.at < self.text.len) {
                    const c = self.text[self.at];
                    if (c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0c) {
                        self.at += 1;
                        continue;
                    }
                    // /* comments */
                    if (c == '/' and self.at + 1 < self.text.len and self.text[self.at + 1] == '*') {
                        var end = self.at + 2;
                        while (end + 1 < self.text.len and !(self.text[end] == '*' and self.text[end + 1] == '/')) end += 1;
                        self.at = if (end + 1 < self.text.len) end + 2 else self.text.len;
                        continue;
                    }
                    break;
                }
            }

            fn next(self: *Parser) Error!void {
                if (self.control) |control| try control.checkpoint();
                self.skip();
                const start = self.at;
                if (start >= self.text.len) {
                    self.current = .{ .tok = .end, .start = start, .end = start };
                    return;
                }
                const c = self.text[start];
                const following: u8 = if (start + 1 < self.text.len) self.text[start + 1] else 0;
                var width: usize = 1;
                const tok: Tok = switch (c) {
                    '$' => blk: {
                        if (following == '"' or (following != 0 and !special(following))) break :blk .variable;
                        break :blk .dollar;
                    },
                    '@' => .at,
                    '.' => if (digit(following)) .number else .dot,
                    '*' => if (following == '*') blk: {
                        width = 2;
                        break :blk .any;
                    } else .star,
                    '[' => .lbracket,
                    ']' => .rbracket,
                    '(' => .lparen,
                    ')' => .rparen,
                    '{' => .lbrace,
                    '}' => .rbrace,
                    ',' => .comma,
                    '?' => .question,
                    '+' => .plus,
                    '-' => .minus,
                    '/' => .slash,
                    '%' => .percent,
                    '=' => if (following == '=') blk: {
                        width = 2;
                        break :blk .eq;
                    } else return error.Syntax,
                    '!' => if (following == '=') blk: {
                        width = 2;
                        break :blk .ne;
                    } else .not_op,
                    '<' => if (following == '=') blk: {
                        width = 2;
                        break :blk .le;
                    } else if (following == '>') blk: {
                        width = 2;
                        break :blk .ne;
                    } else .lt,
                    '>' => if (following == '=') blk: {
                        width = 2;
                        break :blk .ge;
                    } else .gt,
                    '&' => if (following == '&') blk: {
                        width = 2;
                        break :blk .and_op;
                    } else return error.Syntax,
                    '|' => if (following == '|') blk: {
                        width = 2;
                        break :blk .or_op;
                    } else return error.Syntax,
                    '"' => .string,
                    '0'...'9' => .number,
                    // scan.l: a backslash starts a non-quoted string (xnq).
                    '\\' => .ident,
                    else => if (special(c)) return error.Syntax else .ident,
                };
                switch (tok) {
                    .variable => {
                        self.at = start + 1;
                        if (self.text[self.at] == '"') {
                            try self.skipString();
                        } else {
                            while (self.at < self.text.len and !special(self.text[self.at])) self.at += 1;
                        }
                    },
                    .string => {
                        self.at = start;
                        try self.skipString();
                    },
                    .number => {
                        const scanned = scanNumberRule(self.text, start);
                        switch (scanned.rule) {
                            .number => self.at = scanned.end,
                            .other => {
                                self.at = scanned.end;
                                self.current = .{ .tok = .ident, .start = start, .end = self.at };
                                return;
                            },
                            .junk, .realfail => {
                                self.failure = .{ .message = if (scanned.rule == .junk) .trailing_junk else .invalid_numeric, .start = start, .end = scanned.end, .at_end = false };
                                self.failed = true;
                                return error.Syntax;
                            },
                        }
                    },
                    .ident => {
                        self.at = start;
                        while (self.at < self.text.len) {
                            const b = self.text[self.at];
                            if (b == '\\') {
                                if (self.at + 1 >= self.text.len) return self.failAtEnd(.unexpected_backslash);
                                self.at += 2;
                                // \u{XXXXXX}: the braces belong to the escape.
                                if (self.text[self.at - 1] == 'u' and self.at < self.text.len and self.text[self.at] == '{') {
                                    while (self.at < self.text.len and self.text[self.at] != '}') self.at += 1;
                                    if (self.at < self.text.len) self.at += 1;
                                }
                                continue;
                            }
                            if (special(b)) break;
                            self.at += 1;
                        }
                    },
                    else => self.at = start + width,
                }
                self.current = .{ .tok = tok, .start = start, .end = self.at };
            }

            fn skipString(self: *Parser) Error!void {
                // At the opening quote.
                self.at += 1;
                while (true) {
                    if (self.at >= self.text.len) return self.failAtEnd(.unterminated_string);
                    const c = self.text[self.at];
                    self.at += 1;
                    if (c == '"') return;
                    if (c == '\\') {
                        if (self.at >= self.text.len) return self.failAtEnd(.unexpected_backslash);
                        self.at += 1;
                    }
                }
            }

            /// A string escape's failure (jsonpath_scan.l): yytext is
            /// text[from..to].
            fn failEscape(self: *Parser, message: Failure.Message, from: usize, to: usize, err: Error) Error {
                self.failure = .{ .message = message, .start = from, .end = to, .at_end = false };
                self.failed = true;
                return err;
            }

            fn hexCount(self: *const Parser, from: usize, close: usize, limit: usize) usize {
                var count: usize = 0;
                while (count < limit and from + count < close and hexValue(self.text[from + count]) != null) count += 1;
                return count;
            }

            fn failAtEnd(self: *Parser, message: Failure.Message) Error {
                self.failure = .{ .message = message };
                self.failed = true;
                return error.Syntax;
            }

            /// jsonpath_yyerror's yytext for a grammar error at the
            /// current token: a non-quoted string or keyword ends at a
            /// blank run (that run) or else at the end; a quoted string or
            /// variable at its closing quote.
            fn markToken(self: *Parser) void {
                const t = self.current;
                self.failed = true;
                self.failure = .{};
                switch (t.tok) {
                    .end => {},
                    .ident => {
                        var after = t.end;
                        while (after < self.text.len and blankByte(self.text[after])) after += 1;
                        if (after > t.end) self.failure = .{ .start = t.end, .end = after, .at_end = false };
                    },
                    .string => self.failure = .{ .start = t.end - 1, .end = t.end, .at_end = false },
                    .variable => self.failure = if (t.start + 1 < self.text.len and self.text[t.start + 1] == '"')
                        .{ .start = t.end - 1, .end = t.end, .at_end = false }
                    else
                        .{ .start = t.start, .end = t.end, .at_end = false },
                    else => self.failure = .{ .start = t.start, .end = t.end, .at_end = false },
                }
            }

            fn raw(self: *const Parser) []const u8 {
                return self.text[self.current.start..self.current.end];
            }

            fn isWord(self: *const Parser, word: []const u8) bool {
                return self.current.tok == .ident and keyword(self.raw(), word);
            }

            fn isExact(self: *const Parser, word: []const u8) bool {
                return self.current.tok == .ident and types.same(self.raw(), word);
            }

            fn expect(self: *Parser, tok: Tok) Error!void {
                if (self.current.tok != tok) return error.Syntax;
                try self.next();
            }

            fn enter(self: *Parser) Error!void {
                self.depth += 1;
                if (self.depth > max_depth) return error.StatementTooComplex;
            }

            fn leave(self: *Parser) void {
                self.depth -= 1;
            }

            /// Decodes the string token at `start` (opening quote) into data.
            fn decodeString(self: *Parser, start: usize, end: usize) Error!Node {
                const path = self.path;
                const at = path.data_len;
                var index = start + 1;
                const close = end - 1;
                // A run of \u escapes (parseUnicode): where it starts, where
                // its last escape ended, and a pending high surrogate.
                var run_start: usize = index;
                var run_end: usize = 0;
                var high: ?u21 = null;
                while (index < close) {
                    const c = self.text[index];
                    if (high != null and !(c == '\\' and index + 1 < close and self.text[index + 1] == 'u'))
                        return self.failEscape(.surrogate_low, index, index, error.Syntax);
                    index += 1;
                    if (c != '\\') {
                        try path.storeByte(c);
                        continue;
                    }
                    const escape_at = index - 1;
                    const e = self.text[index];
                    index += 1;
                    switch (e) {
                        'b' => try path.storeByte(0x08),
                        'f' => try path.storeByte(0x0c),
                        'n' => try path.storeByte('\n'),
                        'r' => try path.storeByte('\r'),
                        't' => try path.storeByte('\t'),
                        'v' => try path.storeByte(0x0b),
                        'x' => {
                            // {hex_fail}: \x and at most one hex digit.
                            const count = self.hexCount(index, close, 2);
                            if (count < 2) return self.failEscape(.invalid_hex, escape_at, index + count, error.Syntax);
                            const code: u21 = hexValue(self.text[index]).? * 16 + hexValue(self.text[index + 1]).?;
                            index += 2;
                            if (code == 0) return self.failEscape(.unsupported_unicode, escape_at, index, error.UntranslatableCharacter);
                            try path.storeCode(code);
                        },
                        'u' => {
                            if (escape_at != run_end) run_start = escape_at;
                            var code: u21 = 0;
                            if (index < close and self.text[index] == '{') {
                                // \u{h..h}: one to six hex digits.
                                const count = self.hexCount(index + 1, close, 6);
                                if (count == 0 or index + 1 + count >= close or self.text[index + 1 + count] != '}')
                                    return self.failEscape(.invalid_unicode, run_start, index + 1 + count, error.Syntax);
                                var wide: u32 = 0;
                                for (self.text[index + 1 ..][0..count]) |h| wide = wide * 16 + hexValue(h).?;
                                if (wide > 0x10ffff) return error.Syntax;
                                code = @intCast(wide);
                                index += count + 2;
                            } else {
                                // {unicodefail}: fewer than four hex digits.
                                const count = self.hexCount(index, close, 4);
                                if (count < 4) return self.failEscape(.invalid_unicode, run_start, index + count, error.Syntax);
                                code = try self.hex4(&index, close);
                            }
                            run_end = index;
                            // addUnicode's surrogate rules.
                            if (code >= 0xd800 and code <= 0xdbff) {
                                if (high != null) return self.failEscape(.surrogate_high, escape_at, index, error.Syntax);
                                high = code;
                                continue;
                            }
                            if (code >= 0xdc00 and code <= 0xdfff) {
                                const first = high orelse return self.failEscape(.surrogate_low, escape_at, index, error.Syntax);
                                code = 0x10000 + ((first - 0xd800) << 10) + (code - 0xdc00);
                                high = null;
                            }
                            if (code == 0) return self.failEscape(.unsupported_unicode, escape_at, index, error.UntranslatableCharacter);
                            if (code > 0x10ffff) return error.Syntax;
                            try path.storeCode(code);
                        },
                        else => try path.storeByte(e),
                    }
                }
                if (high != null) return self.failEscape(.surrogate_low, close, close, error.Syntax);
                return .{ .kind = .string, .data = @intCast(at), .len = @intCast(path.data_len - at) };
            }

            fn hex4(self: *Parser, index: *usize, close: usize) Error!u21 {
                if (index.* + 4 > close) return error.Syntax;
                var code: u21 = 0;
                for (self.text[index.*..][0..4]) |c| code = code * 16 + (hexValue(c) orelse return error.Syntax);
                index.* += 4;
                return code;
            }

            /// Number token text (underscores dropped, radix values as
            /// decimal) into data.
            fn numberNode(self: *Parser) Error!u16 {
                const text = self.raw();
                const path = self.path;
                const at = path.data_len;
                if (text.len > 2 and text[0] == '0' and (lower(text[1]) == 'x' or lower(text[1]) == 'o' or lower(text[1]) == 'b')) {
                    const base: u64 = if (lower(text[1]) == 'x') 16 else if (lower(text[1]) == 'o') 8 else 2;
                    var value: u64 = 0;
                    var previous_underscore = true;
                    for (text[2..]) |c| {
                        if (c == '_') {
                            if (previous_underscore) return error.Syntax;
                            previous_underscore = true;
                            continue;
                        }
                        const d = hexValue(c) orelse return error.Syntax;
                        if (d >= base) return error.Syntax;
                        previous_underscore = false;
                        const product = @mulWithOverflow(value, base);
                        if (product[1] != 0) return error.NumericValueOutOfRange;
                        const sum = @addWithOverflow(product[0], d);
                        if (sum[1] != 0) return error.NumericValueOutOfRange;
                        value = sum[0];
                    }
                    if (previous_underscore) return error.Syntax;
                    var digits: [24]u8 = undefined;
                    var index: usize = digits.len;
                    while (true) {
                        index -= 1;
                        digits[index] = @intCast('0' + value % 10);
                        value /= 10;
                        if (value == 0) break;
                    }
                    _ = try path.store(digits[index..]);
                } else {
                    var previous: u8 = 0;
                    for (text) |c| {
                        if (c == '_') {
                            if (!digit(previous)) return error.Syntax;
                        } else {
                            if (previous == '_' and !digit(c)) return error.Syntax;
                            try path.storeByte(c);
                        }
                        previous = c;
                    }
                    if (previous == '_') return error.Syntax;
                }
                const node = try path.add(.{ .kind = .number, .data = @intCast(at), .len = @intCast(path.data_len - at) });
                try self.next();
                return node;
            }

            // expr_or_predicate := or
            fn orExpr(self: *Parser) Error!u16 {
                try self.enter();
                defer self.leave();
                var left = try self.andExpr();
                while (self.current.tok == .or_op) {
                    try self.next();
                    const right = try self.andExpr();
                    try self.requirePredicate(left);
                    try self.requirePredicate(right);
                    left = try self.path.add(.{ .kind = .or_op, .a = left, .b = right });
                }
                return left;
            }

            fn andExpr(self: *Parser) Error!u16 {
                var left = try self.notExpr();
                while (self.current.tok == .and_op) {
                    try self.next();
                    const right = try self.notExpr();
                    try self.requirePredicate(left);
                    try self.requirePredicate(right);
                    left = try self.path.add(.{ .kind = .and_op, .a = left, .b = right });
                }
                return left;
            }

            fn notExpr(self: *Parser) Error!u16 {
                if (self.current.tok != .not_op) return self.comparison();
                try self.next();
                // NOT applies to a delimited predicate: ( predicate ) or exists ( ... ).
                if (self.current.tok == .lparen) {
                    try self.next();
                    const inner = try self.orExpr();
                    try self.requirePredicate(inner);
                    try self.expect(.rparen);
                    return self.path.add(.{ .kind = .not_op, .a = inner });
                }
                if (self.isWord("exists")) return self.path.add(.{ .kind = .not_op, .a = try self.existsExpr() });
                return error.Syntax;
            }

            fn existsExpr(self: *Parser) Error!u16 {
                try self.next();
                if (self.current.tok != .lparen) return error.Syntax;
                try self.next();
                const inner = try self.orExpr();
                try self.requireValue(inner);
                try self.expect(.rparen);
                return self.path.add(.{ .kind = .exists, .a = inner });
            }

            fn requirePredicate(self: *Parser, id: u16) Error!void {
                if (!predicateKind(self.path.nodes[id].kind)) return error.Syntax;
            }

            fn requireValue(self: *Parser, id: u16) Error!void {
                const node = &self.path.nodes[id];
                // A parenthesized predicate with accessors is a value.
                if (predicateKind(node.kind) and node.next == none) return error.Syntax;
            }

            fn comparison(self: *Parser) Error!u16 {
                if (self.isWord("exists")) {
                    const save = self.*;
                    try self.next();
                    if (self.current.tok == .lparen) {
                        self.* = save;
                        return self.existsExpr();
                    }
                    self.* = save;
                }
                const left = try self.additive();
                const kind: ?Kind = switch (self.current.tok) {
                    .eq => .eq,
                    .ne => .ne,
                    .lt => .lt,
                    .le => .le,
                    .gt => .gt,
                    .ge => .ge,
                    else => null,
                };
                if (kind) |op| {
                    try self.next();
                    const right = try self.additive();
                    try self.requireValue(left);
                    try self.requireValue(right);
                    return self.path.add(.{ .kind = op, .a = left, .b = right });
                }
                if (self.isWord("starts")) {
                    try self.next();
                    if (!self.isWord("with")) return error.Syntax;
                    try self.next();
                    try self.requireValue(left);
                    var right: u16 = none;
                    if (self.current.tok == .string) {
                        right = try self.path.add(try self.decodeString(self.current.start, self.current.end));
                        try self.next();
                    } else if (self.current.tok == .variable) {
                        right = try self.variableNode();
                    } else return error.Syntax;
                    return self.path.add(.{ .kind = .starts_with, .a = left, .b = right });
                }
                if (self.isWord("like_regex")) {
                    try self.next();
                    try self.requireValue(left);
                    if (self.current.tok != .string) return error.Syntax;
                    const pattern = try self.decodeString(self.current.start, self.current.end);
                    try self.next();
                    var flags: u8 = 0;
                    if (self.isWord("flag")) {
                        try self.next();
                        if (self.current.tok != .string) return error.Syntax;
                        for (self.raw()[1 .. self.raw().len - 1]) |c| flags |= switch (c) {
                            'i' => @as(u8, 1),
                            's' => 2,
                            'm' => 4,
                            'x' => 8,
                            'q' => 16,
                            else => {
                                self.failure = .{ .message = .flag, .flag = c };
                                self.failed = true;
                                return error.Syntax;
                            },
                        };
                        // jspConvertRegexFlags: x only with q.
                        if (flags & 8 != 0 and flags & 16 == 0) {
                            self.failure = .{ .message = .xquery_flag };
                            self.failed = true;
                            return error.UnsupportedStatement;
                        }
                        try self.next();
                    }
                    return self.path.add(.{ .kind = .like_regex, .a = left, .data = pattern.data, .len = pattern.len, .flags = flags });
                }
                return left;
            }

            fn additive(self: *Parser) Error!u16 {
                var left = try self.multiplicative();
                while (self.current.tok == .plus or self.current.tok == .minus) {
                    const kind: Kind = if (self.current.tok == .plus) .add else .sub;
                    try self.next();
                    const right = try self.multiplicative();
                    try self.requireValue(left);
                    try self.requireValue(right);
                    left = try self.path.add(.{ .kind = kind, .a = left, .b = right });
                }
                return left;
            }

            fn multiplicative(self: *Parser) Error!u16 {
                var left = try self.unary();
                while (self.current.tok == .star or self.current.tok == .slash or self.current.tok == .percent) {
                    const kind: Kind = if (self.current.tok == .star) .mul else if (self.current.tok == .slash) .div else .mod;
                    try self.next();
                    const right = try self.unary();
                    try self.requireValue(left);
                    try self.requireValue(right);
                    left = try self.path.add(.{ .kind = kind, .a = left, .b = right });
                }
                return left;
            }

            fn unary(self: *Parser) Error!u16 {
                if (self.current.tok != .plus and self.current.tok != .minus) return self.accessorExpr();
                const minus = self.current.tok == .minus;
                try self.enter();
                defer self.leave();
                try self.next();
                const operand = try self.unary();
                try self.requireValue(operand);
                const node = &self.path.nodes[operand];
                // makeItemUnary folds a signed numeric constant.
                if (node.kind == .number and node.next == none) {
                    if (!minus) return operand;
                    const at = self.path.data_len;
                    const text = self.path.bytes(node);
                    if (text.len > 0 and text[0] == '-') {
                        _ = try self.path.store(text[1..]);
                    } else {
                        try self.path.storeByte('-');
                        _ = try self.path.store(text);
                    }
                    node.data = @intCast(at);
                    node.len = @intCast(self.path.data_len - at);
                    return operand;
                }
                return self.path.add(.{ .kind = if (minus) .minus else .plus, .a = operand });
            }

            fn variableNode(self: *Parser) Error!u16 {
                const text = self.raw();
                var node: Node = .{ .kind = .variable };
                if (text.len > 1 and text[1] == '"') {
                    const decoded = try self.decodeString(self.current.start + 1, self.current.end);
                    node.data = decoded.data;
                    node.len = decoded.len;
                } else {
                    node.data = try self.path.store(text[1..]);
                    node.len = @intCast(text.len - 1);
                }
                try self.next();
                return self.path.add(node);
            }

            /// path_primary accessor_op*
            fn accessorExpr(self: *Parser) Error!u16 {
                var head: u16 = none;
                switch (self.current.tok) {
                    .dollar => {
                        head = try self.path.add(.{ .kind = .root });
                        try self.next();
                    },
                    .at => {
                        if (self.filters == 0 and self.pending == null) self.pending = .current_at_root;
                        head = try self.path.add(.{ .kind = .current });
                        try self.next();
                    },
                    .variable => head = try self.variableNode(),
                    .string => {
                        head = try self.path.add(try self.decodeString(self.current.start, self.current.end));
                        try self.next();
                    },
                    .number => head = try self.numberNode(),
                    .lparen => {
                        try self.enter();
                        defer self.leave();
                        try self.next();
                        head = try self.orExpr();
                        try self.expect(.rparen);
                        // ( predicate ) is unknown
                        if (predicateKind(self.path.nodes[head].kind) and self.isWord("is")) {
                            try self.next();
                            if (!self.isWord("unknown")) return error.Syntax;
                            try self.next();
                            return self.path.add(.{ .kind = .is_unknown, .a = head });
                        }
                        // `( expr ) accessor...` appends the accessors to the
                        // end of the expression's own chain (makeItemList).
                        if (!self.accessorFollows()) return head;
                    },
                    .ident => {
                        if (self.isExact("true")) {
                            head = try self.path.add(.{ .kind = .true_value });
                        } else if (self.isExact("false")) {
                            head = try self.path.add(.{ .kind = .false_value });
                        } else if (self.isExact("null")) {
                            head = try self.path.add(.{ .kind = .null_value });
                        } else if (self.isWord("last")) {
                            if (self.subscripts == 0 and self.pending == null) self.pending = .last_outside;
                            head = try self.path.add(.{ .kind = .last });
                        } else return error.Syntax;
                        try self.next();
                    },
                    else => return error.Syntax,
                }
                var tail = head;
                while (self.path.nodes[tail].next != none) tail = self.path.nodes[tail].next;
                while (self.accessorFollows()) {
                    const step = try self.accessor();
                    self.path.nodes[tail].next = step;
                    tail = step;
                }
                return head;
            }

            fn accessorFollows(self: *const Parser) bool {
                return self.current.tok == .dot or self.current.tok == .lbracket or self.current.tok == .question;
            }

            fn accessor(self: *Parser) Error!u16 {
                switch (self.current.tok) {
                    .question => {
                        try self.next();
                        if (self.current.tok != .lparen) return error.Syntax;
                        try self.next();
                        self.filters += 1;
                        const predicate = try self.orExpr();
                        self.filters -= 1;
                        try self.requirePredicate(predicate);
                        try self.expect(.rparen);
                        return self.path.add(.{ .kind = .filter, .a = predicate });
                    },
                    .lbracket => {
                        try self.next();
                        if (self.current.tok == .star) {
                            try self.next();
                            try self.expect(.rbracket);
                            return self.path.add(.{ .kind = .any_array });
                        }
                        const array = try self.path.add(.{ .kind = .index_array });
                        var tail: u16 = none;
                        self.subscripts += 1;
                        while (true) {
                            const from = try self.orExpr();
                            try self.requireValue(from);
                            var to: u16 = none;
                            if (self.isWord("to")) {
                                try self.next();
                                to = try self.orExpr();
                                try self.requireValue(to);
                            }
                            const subscript = try self.path.add(.{ .kind = .subscript, .a = from, .b = to });
                            if (tail == none) self.path.nodes[array].a = subscript else self.path.nodes[tail].sibling = subscript;
                            tail = subscript;
                            if (self.current.tok != .comma) break;
                            try self.next();
                        }
                        self.subscripts -= 1;
                        try self.expect(.rbracket);
                        return array;
                    },
                    .dot => {
                        try self.next();
                        switch (self.current.tok) {
                            .star => {
                                try self.next();
                                return self.path.add(.{ .kind = .any_key });
                            },
                            .any => {
                                try self.next();
                                var node: Node = .{ .kind = .any, .first = 0, .last = last_level };
                                if (self.current.tok == .lbrace) {
                                    try self.next();
                                    node.first = try self.level();
                                    node.last = node.first;
                                    if (self.isWord("to")) {
                                        try self.next();
                                        node.last = try self.level();
                                    }
                                    try self.expect(.rbrace);
                                }
                                return self.path.add(node);
                            },
                            .string => {
                                var node = try self.decodeString(self.current.start, self.current.end);
                                node.kind = .key;
                                try self.next();
                                return self.path.add(node);
                            },
                            .ident => {
                                const name = self.raw();
                                if (hasBackslash(name)) {
                                    // Escapes in a non-quoted key decode like a quoted one.
                                    var node = try self.decodeString(self.current.start - 1, self.current.end + 1);
                                    node.kind = .key;
                                    try self.next();
                                    return self.path.add(node);
                                }
                                try self.next();
                                if (self.current.tok == .lparen) return self.methodCall(name);
                                const data = try self.path.store(name);
                                return self.path.add(.{ .kind = .key, .data = data, .len = @intCast(name.len) });
                            },
                            .variable, .dollar => return error.Syntax,
                            else => return error.Syntax,
                        }
                    },
                    else => return error.Syntax,
                }
            }

            fn level(self: *Parser) Error!u32 {
                if (self.isWord("last")) {
                    try self.next();
                    return last_level;
                }
                if (self.current.tok != .number) return error.Syntax;
                var value: u64 = 0;
                for (self.raw()) |c| {
                    if (!digit(c)) return error.Syntax;
                    value = value * 10 + (c - '0');
                    if (value >= last_level) return error.Syntax;
                }
                try self.next();
                return @intCast(value);
            }

            /// `.name(` seen; the current token is `(`.
            fn methodCall(self: *Parser, name: []const u8) Error!u16 {
                var method: ?Method = null;
                for (method_names, 0..) |candidate, index| if (keyword(name, candidate)) {
                    method = @enumFromInt(index);
                };
                const kind = method orelse return error.Syntax;
                try self.next();
                var node: Node = .{ .kind = .method, .method = kind };
                switch (kind) {
                    .datetime => if (self.current.tok == .string) {
                        node.a = try self.path.add(try self.decodeString(self.current.start, self.current.end));
                        try self.next();
                    },
                    .decimal => if (self.current.tok != .rparen) {
                        node.a = try self.signedInteger();
                        if (self.current.tok == .comma) {
                            try self.next();
                            node.b = try self.signedInteger();
                        }
                    },
                    .time, .time_tz, .timestamp, .timestamp_tz => if (self.current.tok != .rparen) {
                        // opt_datetime_precision is an unsigned INT_P.
                        if (self.current.tok == .minus or self.current.tok == .plus) return error.Syntax;
                        node.a = try self.signedInteger();
                    },
                    else => {},
                }
                try self.expect(.rparen);
                return self.path.add(node);
            }

            fn signedInteger(self: *Parser) Error!u16 {
                var negative = false;
                if (self.current.tok == .minus or self.current.tok == .plus) {
                    negative = self.current.tok == .minus;
                    try self.next();
                }
                if (self.current.tok != .number) return error.Syntax;
                for (self.raw()) |c| if (!digit(c)) return error.Syntax;
                const at = self.path.data_len;
                if (negative) try self.path.storeByte('-');
                _ = try self.path.store(self.raw());
                try self.next();
                return self.path.add(.{ .kind = .number, .data = @intCast(at), .len = @intCast(self.path.data_len - at) });
            }
        };

        /// jsonpath_in: parses `text` (lax/strict mode, then one
        /// expression or predicate).
        pub fn parse(self: *Self, text: []const u8, control: ?*types.ExecutionControl) Error!void {
            self.* = .{};
            var parser: Parser = .{ .path = self, .text = text, .control = control };
            self.parseWith(&parser) catch |err| {
                if (!parser.failed) parser.markToken();
                self.failure = parser.failure;
                return err;
            };
            if (parser.pending) |message| {
                self.failure = .{ .message = message };
                return error.Syntax;
            }
        }

        fn parseWith(self: *Self, parser_in: *Parser) Error!void {
            const parser = parser_in;
            try parser.next();
            if (parser.isWord("strict") or parser.isWord("lax")) {
                const save = parser.*;
                const strict = parser.isWord("strict");
                try parser.next();
                // `lax` / `strict` alone are keys of nothing: a mode needs a path.
                if (parser.current.tok == .end) {
                    parser.* = save;
                } else self.lax = !strict;
            }
            if (parser.current.tok == .end) {
                // An empty input parses to nothing (jsonpath_in's error).
                parser.failure = .{ .message = .empty };
                parser.failed = true;
                return error.Syntax;
            }
            self.root = try parser.orExpr();
            if (parser.current.tok != .end) return error.Syntax;
        }

        // ---- canonical output ------------------------------------------------

        pub const Out = struct {
            bytes: []u8,
            len: usize = 0,
            /// Compares the output with these bytes instead of writing it
            /// (TextCapacity at the first difference).
            expect: ?[]const u8 = null,

            fn append(self: *Out, value: []const u8) Error!void {
                if (self.expect) |expected| {
                    if (value.len > expected.len - self.len or !types.same(expected[self.len..][0..value.len], value)) return error.TextCapacity;
                    self.len += value.len;
                    return;
                }
                if (value.len > self.bytes.len - self.len) return error.TextCapacity;
                @memcpy(self.bytes[self.len..][0..value.len], value);
                self.len += value.len;
            }

            fn byte(self: *Out, value: u8) Error!void {
                return self.append(&.{value});
            }

            fn escaped(self: *Out, value: []const u8) Error!void {
                try self.byte('"');
                for (value) |c| switch (c) {
                    '"' => try self.append("\\\""),
                    '\\' => try self.append("\\\\"),
                    0x08 => try self.append("\\b"),
                    0x0c => try self.append("\\f"),
                    '\n' => try self.append("\\n"),
                    '\r' => try self.append("\\r"),
                    '\t' => try self.append("\\t"),
                    else => if (c < 0x20) {
                        const hex = "0123456789abcdef";
                        try self.append(&.{ '\\', 'u', '0', '0', hex[c >> 4], hex[c & 15] });
                    } else try self.byte(c),
                };
                try self.byte('"');
            }

            fn unsigned(self: *Out, value: u32) Error!void {
                var digits: [10]u8 = undefined;
                var index: usize = digits.len;
                var rest = value;
                while (true) {
                    index -= 1;
                    digits[index] = @intCast('0' + rest % 10);
                    rest /= 10;
                    if (rest == 0) break;
                }
                try self.append(digits[index..]);
            }
        };

        /// jsonpath_out: the canonical text of the parsed path.
        pub fn print(self: *const Self, out: *Out, comptime digits: usize) Error!void {
            if (!self.lax) try out.append("strict ");
            try self.printItem(out, self.root, false, true, digits, 0);
        }

        /// The canonical text of a numeric constant kept out of line.
        noinline fn longNumber(text: []const u8, out: *Out, comptime digits: usize) Error!void {
            const N = numeric.Ops(digits);
            var limbs: [2048]u8 = undefined;
            var region: types.ValueBytes = .{ .bytes = &limbs };
            const value = try N.parseIn(text, &region);
            var buffer: [4096]u8 = undefined;
            try out.append(try N.format(&value, &buffer));
        }

        fn printItem(self: *const Self, out: *Out, start: u16, in_key_first: bool, brackets_first: bool, comptime digits: usize, depth: usize) Error!void {
            if (depth > max_depth + 2) return error.StatementTooComplex;
            var id = start;
            var in_key = in_key_first;
            var brackets = brackets_first;
            while (id != none) {
                const v = &self.nodes[id];
                switch (v.kind) {
                    .and_op, .or_op, .eq, .ne, .lt, .gt, .le, .ge, .add, .sub, .mul, .div, .mod, .starts_with => {
                        if (brackets) try out.byte('(');
                        const left = &self.nodes[v.a];
                        try self.printItem(out, v.a, false, priority(left.kind) <= priority(v.kind), digits, depth + 1);
                        try out.byte(' ');
                        try out.append(operatorName(v.kind));
                        try out.byte(' ');
                        const right = &self.nodes[v.b];
                        try self.printItem(out, v.b, false, priority(right.kind) <= priority(v.kind), digits, depth + 1);
                        if (brackets) try out.byte(')');
                    },
                    .like_regex => {
                        if (brackets) try out.byte('(');
                        const left = &self.nodes[v.a];
                        try self.printItem(out, v.a, false, priority(left.kind) <= priority(v.kind), digits, depth + 1);
                        try out.append(" like_regex ");
                        try out.escaped(self.bytes(v));
                        if (v.flags != 0) {
                            try out.append(" flag \"");
                            if (v.flags & 1 != 0) try out.byte('i');
                            if (v.flags & 2 != 0) try out.byte('s');
                            if (v.flags & 4 != 0) try out.byte('m');
                            if (v.flags & 8 != 0) try out.byte('x');
                            if (v.flags & 16 != 0) try out.byte('q');
                            try out.byte('"');
                        }
                        if (brackets) try out.byte(')');
                    },
                    .plus, .minus => {
                        if (brackets) try out.byte('(');
                        try out.byte(if (v.kind == .plus) '+' else '-');
                        const operand = &self.nodes[v.a];
                        try self.printItem(out, v.a, false, priority(operand.kind) <= priority(v.kind), digits, depth + 1);
                        if (brackets) try out.byte(')');
                    },
                    .not_op => {
                        try out.append("!(");
                        try self.printItem(out, v.a, false, false, digits, depth + 1);
                        try out.byte(')');
                    },
                    .is_unknown => {
                        try out.byte('(');
                        try self.printItem(out, v.a, false, false, digits, depth + 1);
                        try out.append(") is unknown");
                    },
                    .exists => {
                        try out.append("exists (");
                        try self.printItem(out, v.a, false, false, digits, depth + 1);
                        try out.byte(')');
                    },
                    .filter => {
                        try out.append("?(");
                        try self.printItem(out, v.a, false, false, digits, depth + 1);
                        try out.byte(')');
                    },
                    .root => try out.byte('$'),
                    .current => try out.byte('@'),
                    .last => try out.append("last"),
                    .variable => {
                        try out.byte('$');
                        try out.escaped(self.bytes(v));
                    },
                    .null_value => try out.append("null"),
                    .true_value => try out.append("true"),
                    .false_value => try out.append("false"),
                    .string => try out.escaped(self.bytes(v)),
                    .number => {
                        if (v.next != none) try out.byte('(');
                        const N = numeric.Ops(digits);
                        if (N.parse(self.bytes(v))) |value| {
                            var buffer: [numeric.format_bytes]u8 = undefined;
                            try out.append(try N.format(&value, &buffer));
                        } else |err| {
                            if (err != error.NumericCapacity) return err;
                            try longNumber(self.bytes(v), out, digits);
                        }
                        if (v.next != none) try out.byte(')');
                    },
                    .key => {
                        if (in_key) try out.byte('.');
                        try out.escaped(self.bytes(v));
                    },
                    .any_key => {
                        if (in_key) try out.byte('.');
                        try out.byte('*');
                    },
                    .any_array => try out.append("[*]"),
                    .index_array => {
                        try out.byte('[');
                        var subscript = v.a;
                        var first = true;
                        while (subscript != none) : (subscript = self.nodes[subscript].sibling) {
                            if (!first) try out.byte(',');
                            first = false;
                            const s = &self.nodes[subscript];
                            try self.printItem(out, s.a, false, false, digits, depth + 1);
                            if (s.b != none) {
                                try out.append(" to ");
                                try self.printItem(out, s.b, false, false, digits, depth + 1);
                            }
                        }
                        try out.byte(']');
                    },
                    .any => {
                        if (in_key) try out.byte('.');
                        if (v.first == 0 and v.last == last_level) {
                            try out.append("**");
                        } else if (v.first == v.last) {
                            if (v.first == last_level) try out.append("**{last}") else {
                                try out.append("**{");
                                try out.unsigned(v.first);
                                try out.byte('}');
                            }
                        } else if (v.first == last_level) {
                            try out.append("**{last to ");
                            try out.unsigned(v.last);
                            try out.byte('}');
                        } else if (v.last == last_level) {
                            try out.append("**{");
                            try out.unsigned(v.first);
                            try out.append(" to last}");
                        } else {
                            try out.append("**{");
                            try out.unsigned(v.first);
                            try out.append(" to ");
                            try out.unsigned(v.last);
                            try out.byte('}');
                        }
                    },
                    .method => {
                        try out.byte('.');
                        try out.append(method_names[@intFromEnum(v.method)]);
                        try out.byte('(');
                        if (v.a != none) try self.printItem(out, v.a, false, false, digits, depth + 1);
                        if (v.b != none) {
                            try out.byte(',');
                            try self.printItem(out, v.b, false, false, digits, depth + 1);
                        }
                        try out.byte(')');
                    },
                    .subscript => return error.Syntax,
                }
                id = v.next;
                in_key = true;
                brackets = true;
            }
        }
    };
}

/// Errors that a silent evaluation (the `silent` argument, @? and @@)
/// turns into "no result" and a predicate turns into unknown: those
/// jsonpath_exec.c raises through RETURN_ERROR. Engine capacity limits,
/// cancellation, a missing variable and unsupported features never are.
pub fn suppressible(err: Error) bool {
    return switch (err) {
        error.SqlJsonArrayNotFound, error.SqlJsonMemberNotFound, error.SqlJsonObjectNotFound, error.InvalidSqlJsonSubscript,
        error.SingletonSqlJsonItemRequired, error.NonNumericSqlJsonItem, error.SqlJsonNumberNotFound, error.SqlJsonScalarRequired,
        error.SqlJsonItemCannotBeCast, error.DivisionByZero, error.NumericValueOutOfRange, error.InvalidArgumentForSqlJsonDatetimeFunction => true,
        else => false,
    };
}

pub fn Engine(comptime config: types.Config) type {
    const J = jsonb.Jsonb(config.text_bytes, config.json_depth, config.numeric_digits);
    const N = numeric.Ops(config.numeric_digits);
    const Io = value_module.Io(config);
    const Tag = jsonb.Tag;
    return struct {
        /// Decoded literals, keys and names of a parsed path: at most its
        /// text's length; not tied to the cell size, so a small-cell build
        /// still takes paths of ordinary length.
        pub const path_bytes = @max(config.text_bytes, 4096);
        pub const P = Path(config.jsonpath_nodes, path_bytes);
        pub const Documents = J;

        /// One SQL/JSON item: an encoded JSONB value at `at` of `bytes`
        /// (the document, the vars object or the scratch buffer). A
        /// datetime item (the datetime methods) is its XSD text as a JSONB
        /// string plus its typed value in `dt`, so outputs see a string.
        pub const Item = struct { bytes: []const u8, at: usize, dt: Datetime = .{} };

        pub const Datetime = struct { kind: ?formats.DatetimeKind = null, value: i64 = 0, tz: i32 = 0 };

        pub const Sink = struct {
            context: ?*anyopaque = null,
            /// Receives one result item; true stops the evaluation.
            emit: *const fn (?*anyopaque, Item) Error!bool,
        };

        pub const Tri = enum { false_value, true_value, unknown };

        /// A PASSING variable of a date / time type and its value.
        pub const TypedVar = struct { name: []const u8, dt: Datetime };

        pub const Context = struct {
            path: *const P,
            root: Item,
            current: Item,
            vars: ?[]const u8 = null,
            /// PASSING date / time values: datetime items, not strings.
            typed_vars: []const TypedVar = &.{},
            lax: bool = true,
            ignore_structural: bool = true,
            /// executeJsonPath without a result list (lax exists): the
            /// root's items are only counted (executeUnaryArithmExpr skips
            /// non-numeric operands then).
            discard_results: bool = false,
            array_size: i64 = -1,
            /// Computed values (literals, arithmetic, item methods) while a
            /// frame emits them; released by that frame.
            scratch: J.Buffer = .{},
            /// Copies of computed values a collector keeps on the item
            /// stack; released with it.
            kept: J.Buffer = .{},
            items: [config.jsonpath_items]Item = undefined,
            item_len: usize = 0,
            depth: usize = 0,
            stopped: bool = false,
            control: ?*types.ExecutionControl = null,
            session: *const value_module.Session,
            /// keyvalue() ids: the base object (its bytes, container and
            /// id: 0 the context item, 1 the vars object, then one per
            /// generated key-value object) and the next generated id.
            base_bytes: []const u8 = &.{},
            base_at: usize = 0,
            base_id: i64 = 0,
            next_object_id: i64 = 1,
            /// The *_tz functions: datetime conversions may use the session
            /// time zone.
            use_tz: bool = false,
            /// A planning-time probe (E.Context.planning): what it computes
            /// may be thrown away, so it sends no WARNING.
            quiet: bool = false,
            /// `scratch` and `kept` memory from the top of the statement
            /// value region (inline cell-sized buffers without one);
            /// given back by done().
            claim: Io.TopClaim = .{},
        };

        /// Parses and prints `text` (jsonpath_in + jsonpath_out).
        pub fn canonical(text: []const u8, out: []u8, control: ?*types.ExecutionControl) Error![]const u8 {
            var path: P = undefined;
            try path.parse(text, control);
            if (checkRegexes(&path) != null) return error.InvalidRegularExpression;
            var printed: P.Out = .{ .bytes = out };
            try path.print(&printed, config.numeric_digits);
            return out[0..printed.len];
        }

        /// Why `text` does not parse (the input error path only).
        pub noinline fn diagnose(text: []const u8) Failure {
            var path: P = undefined;
            path.parse(text, null) catch return path.failure;
            return .{};
        }

        /// A stored jsonpath value is its own canonical text (compared as
        /// it prints, so a path of any length is checked).
        pub fn validStored(text: []const u8) bool {
            var path: P = undefined;
            path.parse(text, null) catch return false;
            var printed: P.Out = .{ .bytes = &.{}, .expect = text };
            path.print(&printed, config.numeric_digits) catch return false;
            return printed.len == text.len;
        }

        /// Starts an evaluation of `path` over `document` (the jsonb
        /// bytes); `vars` must be a JSONB object (22023).
        pub fn init(ctx: *Context, path: *const P, document: []const u8, vars: ?[]const u8, control: ?*types.ExecutionControl, session: *const value_module.Session) Error!void {
            try initItem(ctx, path, .{ .bytes = document, .at = 0 }, vars, control, session);
            // The jsonb_path_* functions' vars are one base object (their
            // default is '{}').
            ctx.next_object_id = 2;
        }

        /// As init, with an item of another evaluation as `$` (JSON_TABLE
        /// column paths over a row item).
        pub fn initItem(ctx: *Context, path: *const P, root: Item, vars: ?[]const u8, control: ?*types.ExecutionControl, session: *const value_module.Session) Error!void {
            if (vars) |object| if (object[0] != @intFromEnum(Tag.object)) {
                if (session.report) |report| _ = report.begin(error.InvalidParameterValue).message("\"vars\" argument is not an object", .{})
                    .detail("Jsonpath parameters should be encoded as key-value pairs of \"vars\" object.", .{});
                return error.InvalidParameterValue;
            };
            ctx.* = .{ .path = path, .root = root, .current = root, .vars = vars, .lax = path.lax, .ignore_structural = path.lax, .control = control, .session = session,
                .base_bytes = root.bytes, .base_at = root.at, .next_object_id = 1 + @as(i64, @intCast(if (vars) |object| jsonb.countAt(object, 0) else 0)) };
            // Computed values may outgrow a cell (value-heap lane).
            const memory = ctx.claim.take(session, 4);
            if (memory.len != 0) {
                ctx.scratch.wide = memory[0 .. memory.len / 2];
                ctx.kept.wide = memory[memory.len / 2 ..];
            }
        }

        /// Ends an evaluation started by init or initItem: its working
        /// memory goes back to the statement value region. Evaluations end
        /// in the reverse order of their starts.
        pub fn done(ctx: *Context) void {
            ctx.claim.release();
            ctx.claim = .{};
        }

        /// Runs the whole path; every result item goes to `sink`.
        pub fn run(ctx: *Context, sink: *const Sink) Error!bool {
            ctx.stopped = false;
            return execute(ctx, ctx.path.root, ctx.root, sink);
        }

        pub fn tagOf(item: Item) Tag {
            return @enumFromInt(item.bytes[item.at]);
        }

        fn container(item: Item) bool {
            const tag = tagOf(item);
            return tag == .array or tag == .object;
        }

        fn enter(ctx: *Context) Error!void {
            if (ctx.control) |control| try control.checkpoint();
            ctx.depth += 1;
            if (ctx.depth > config.jsonpath_nodes + config.json_depth + 8) return error.StatementTooComplex;
        }

        /// Raises `err` with jsonpath_exec.c's message for it.
        fn fail(ctx: *const Context, err: Error, comptime format: []const u8, args: anytype) Error {
            if (ctx.session.report) |report| _ = report.begin(err).message(format, args);
            return err;
        }

        /// An item method's "can only be applied to ..." error.
        fn methodFail(ctx: *const Context, err: Error, which: Method, comptime what: []const u8) Error {
            return fail(ctx, err, "jsonpath item method .{s}() can only be applied to " ++ what, .{method_names[@intFromEnum(which)]});
        }

        /// A conversion method's argument its target type rejects.
        fn argumentFail(ctx: *const Context, which: Method, argument: []const u8, type_name: []const u8) Error {
            return fail(ctx, error.NonNumericSqlJsonItem, "argument \"{s}\" of jsonpath item method .{s}() is invalid for type {s}", .{ argument, method_names[@intFromEnum(which)], type_name });
        }

        /// make_numeric_typmod_safe's 22023 (suppressible here: a silent
        /// .decimal() call yields nothing, as PostgreSQL's soft error).
        fn typmodFail(ctx: *const Context, comptime format: []const u8, value: i64) Error {
            if (ctx.session.report) |report| _ = report.begin(error.NonNumericSqlJsonItem).message(format, .{value}).state("22023");
            return error.NonNumericSqlJsonItem;
        }

        fn nanFail(ctx: *const Context, which: Method) Error {
            return fail(ctx, error.NonNumericSqlJsonItem, "NaN or Infinity is not allowed for jsonpath item method .{s}()", .{method_names[@intFromEnum(which)]});
        }

        /// numeric_out of a number item (its text in an error message).
        /// An out-of-line number's text is in the free end of `kept`, valid
        /// until the next item is kept.
        fn numberText(ctx: *Context, item: Item, buffer: *[numeric.format_bytes]u8) Error![]const u8 {
            const value = numberOf(item);
            if (value.long) return N.format(&value, ctx.kept.data()[ctx.kept.len..]);
            return N.format(&value, buffer);
        }

        /// Out-of-line numbers a computation builds in the statement value
        /// region: give() returns their bytes once the result is an item.
        const Numbers = struct {
            region: numeric.Region,
            used: usize,

            fn hold(ctx: *const Context) Numbers {
                const region = Io.spillRegion(ctx.session);
                return .{ .region = region, .used = if (region) |bytes| bytes.used else 0 };
            }

            fn give(self: *const Numbers) void {
                if (self.region) |bytes| bytes.used = self.used;
            }
        };

        const Mark = struct { items: usize, scratch: usize, kept: usize };

        /// Item stack discipline: a consumer marks, collects operands,
        /// computes and releases before it emits anything; a producer
        /// releases only the scratch bytes of what it emitted (a collector
        /// downstream copied them into `kept`).
        fn mark(ctx: *const Context) Mark {
            return .{ .items = ctx.item_len, .scratch = ctx.scratch.len, .kept = ctx.kept.len };
        }

        fn release(ctx: *Context, at: Mark) void {
            ctx.item_len = at.items;
            ctx.scratch.len = at.scratch;
            ctx.kept.len = at.kept;
        }

        fn scratchItem(ctx: *Context, start: usize) Item {
            return .{ .bytes = ctx.scratch.data(), .at = start };
        }

        fn numberItem(ctx: *Context, value: *const numeric.Numeric) Error!Item {
            const start = ctx.scratch.len;
            try J.writeNumber(&ctx.scratch, value);
            return scratchItem(ctx, start);
        }

        fn stringItem(ctx: *Context, value: []const u8) Error!Item {
            const start = ctx.scratch.len;
            try J.writeString(&ctx.scratch, value);
            return scratchItem(ctx, start);
        }

        fn tagItem(ctx: *Context, tag: Tag) Error!Item {
            const start = ctx.scratch.len;
            try ctx.scratch.byte(@intFromEnum(tag));
            return scratchItem(ctx, start);
        }

        pub fn numberOf(item: Item) numeric.Numeric {
            return jsonb.numberAt(item.bytes, item.at);
        }

        pub fn stringOf(item: Item) []const u8 {
            return jsonb.stringAt(item.bytes, item.at);
        }

        /// The chained accessor after `node`, or the sink.
        fn next(ctx: *Context, node: *const Node, item: Item, sink: *const Sink) Error!bool {
            if (node.next != none) return execute(ctx, node.next, item, sink);
            if (ctx.stopped) return true;
            if (try sink.emit(sink.context, item)) ctx.stopped = true;
            return true;
        }

        fn execute(ctx: *Context, id: u16, item: Item, sink: *const Sink) Error!bool {
            try enter(ctx);
            defer ctx.depth -= 1;
            const node = &ctx.path.nodes[id];
            switch (node.kind) {
                .root => {
                    const saved = .{ ctx.base_bytes, ctx.base_at, ctx.base_id };
                    ctx.base_bytes = ctx.root.bytes;
                    ctx.base_at = ctx.root.at;
                    ctx.base_id = 0;
                    defer {
                        ctx.base_bytes = saved[0];
                        ctx.base_at = saved[1];
                        ctx.base_id = saved[2];
                    }
                    return next(ctx, node, ctx.root, sink);
                },
                .current => return next(ctx, node, ctx.current, sink),
                .variable => {
                    const scratch_at = ctx.scratch.len;
                    defer ctx.scratch.len = scratch_at;
                    const found = try variable(ctx, node);
                    const saved = .{ ctx.base_bytes, ctx.base_at, ctx.base_id };
                    ctx.base_bytes = ctx.vars.?;
                    ctx.base_at = 0;
                    ctx.base_id = 1;
                    defer {
                        ctx.base_bytes = saved[0];
                        ctx.base_at = saved[1];
                        ctx.base_id = saved[2];
                    }
                    return next(ctx, node, found, sink);
                },
                .null_value, .true_value, .false_value, .number, .string, .last => {
                    const at = ctx.scratch.len;
                    defer ctx.scratch.len = at;
                    return next(ctx, node, try literal(ctx, node), sink);
                },
                .key => return keyAccessor(ctx, node, item, sink, ctx.lax),
                .any_key => return anyKey(ctx, node, item, sink, ctx.lax),
                .any_array => {
                    if (tagOf(item) == .array) {
                        var found = false;
                        var members = jsonb.Members.init(item.bytes, item.at);
                        while (members.next()) |member| {
                            if (ctx.stopped) break;
                            found = try next(ctx, node, .{ .bytes = item.bytes, .at = member.value }, sink) or found;
                        }
                        return found;
                    }
                    if (ctx.lax) return next(ctx, node, item, sink);
                    if (!ctx.ignore_structural) return fail(ctx, error.SqlJsonArrayNotFound, "jsonpath wildcard array accessor can only be applied to an array", .{});
                    return false;
                },
                .index_array => return indexArray(ctx, node, item, sink),
                .any => return anyLevels(ctx, node, item, sink),
                .filter => return filter(ctx, node, item, sink, ctx.lax),
                .method => return method(ctx, node, item, sink, ctx.lax),
                .add, .sub, .mul, .div, .mod => return arithmetic(ctx, node, item, sink),
                .plus, .minus => return unaryArithmetic(ctx, node, item, sink),
                .eq, .ne, .lt, .le, .gt, .ge, .and_op, .or_op, .not_op, .is_unknown, .exists, .starts_with, .like_regex => {
                    // A predicate used as a value: true, false or null.
                    const state = try boolean(ctx, id, item);
                    const at = ctx.scratch.len;
                    defer ctx.scratch.len = at;
                    const result = try tagItem(ctx, switch (state) {
                        .true_value => .true_value,
                        .false_value => .false_value,
                        .unknown => .null_value,
                    });
                    return next(ctx, node, result, sink);
                },
                .subscript => return error.Syntax,
            }
        }

        fn variable(ctx: *Context, node: *const Node) Error!Item {
            const name = ctx.path.bytes(node);
            const object = ctx.vars orelse return fail(ctx, error.UndefinedObject, "could not find jsonpath variable \"{s}\"", .{name});
            var members = jsonb.Members.init(object, 0);
            while (members.next()) |member| if (types.same(member.key, name)) {
                // A date / time value passed in is a datetime item
                // (JsonItemFromDatum, its zone 0), shown as XSD text.
                for (ctx.typed_vars) |typed| if (types.same(typed.name, name)) {
                    var buffer: [64]u8 = undefined;
                    const shown = temporal.formatXsd(@intFromEnum(typed.dt.kind.?), typed.dt.value, typed.dt.tz, &buffer);
                    var out = try stringItem(ctx, shown);
                    out.dt = typed.dt;
                    return out;
                };
                return .{ .bytes = object, .at = member.value };
            };
            return fail(ctx, error.UndefinedObject, "could not find jsonpath variable \"{s}\"", .{name});
        }

        fn literal(ctx: *Context, node: *const Node) Error!Item {
            return switch (node.kind) {
                .null_value => tagItem(ctx, .null_value),
                .true_value => tagItem(ctx, .true_value),
                .false_value => tagItem(ctx, .false_value),
                .string => stringItem(ctx, ctx.path.bytes(node)),
                .number => blk: {
                    const numbers: Numbers = .hold(ctx);
                    defer numbers.give();
                    const value = try N.parseIn(ctx.path.bytes(node), numbers.region);
                    break :blk numberItem(ctx, &value);
                },
                else => blk: {
                    // `last`: the innermost array subscript's last index.
                    if (ctx.array_size < 0) return error.Syntax;
                    const value = N.fromInt(ctx.array_size - 1);
                    break :blk numberItem(ctx, &value);
                },
            };
        }

        fn keyAccessor(ctx: *Context, node: *const Node, item: Item, sink: *const Sink, unwrap: bool) Error!bool {
            switch (tagOf(item)) {
                .object => {
                    const key = ctx.path.bytes(node);
                    var members = jsonb.Members.init(item.bytes, item.at);
                    while (members.next()) |member| {
                        if (types.same(member.key, key)) return next(ctx, node, .{ .bytes = item.bytes, .at = member.value }, sink);
                    }
                    if (!ctx.ignore_structural) return fail(ctx, error.SqlJsonMemberNotFound, "JSON object does not contain key \"{s}\"", .{key});
                    return false;
                },
                .array => if (unwrap) {
                    var found = false;
                    var members = jsonb.Members.init(item.bytes, item.at);
                    while (members.next()) |member| {
                        if (ctx.stopped) break;
                        found = try keyAccessor(ctx, node, .{ .bytes = item.bytes, .at = member.value }, sink, false) or found;
                    }
                    return found;
                },
                else => {},
            }
            if (!ctx.ignore_structural) return fail(ctx, error.SqlJsonMemberNotFound, "jsonpath member accessor can only be applied to an object", .{});
            return false;
        }

        fn anyKey(ctx: *Context, node: *const Node, item: Item, sink: *const Sink, unwrap: bool) Error!bool {
            const tag = tagOf(item);
            if (tag == .object or (tag == .array and unwrap)) {
                var found = false;
                var members = jsonb.Members.init(item.bytes, item.at);
                while (members.next()) |member| {
                    if (ctx.stopped) break;
                    const value: Item = .{ .bytes = item.bytes, .at = member.value };
                    found = (if (tag == .object) try next(ctx, node, value, sink) else try anyKey(ctx, node, value, sink, false)) or found;
                }
                return found;
            }
            if (!ctx.ignore_structural) return fail(ctx, error.SqlJsonObjectNotFound, "jsonpath wildcard member accessor can only be applied to an object", .{});
            return false;
        }

        fn elementAt(item: Item, index: i64) Item {
            var members = jsonb.Members.init(item.bytes, item.at);
            var position: i64 = 0;
            while (members.next()) |member| : (position += 1) if (position == index) return .{ .bytes = item.bytes, .at = member.value };
            return item;
        }

        /// A subscript: exactly one numeric item, truncated, in int4 (22033).
        fn arrayIndex(ctx: *Context, id: u16, item: Item) Error!i64 {
            const at = mark(ctx);
            defer release(ctx, at);
            const range = try collect(ctx, id, item, false);
            if (range.end - range.start != 1 or tagOf(ctx.items[range.start]) != .number) return fail(ctx, error.InvalidSqlJsonSubscript, "jsonpath array subscript is not a single numeric value", .{});
            const value = numberOf(ctx.items[range.start]);
            const numbers: Numbers = .hold(ctx);
            defer numbers.give();
            const whole = try N.truncIn(&value, 0, numbers.region);
            return N.toInt(&whole, -2147483648, 2147483647) catch fail(ctx, error.InvalidSqlJsonSubscript, "jsonpath array subscript is out of integer range", .{});
        }

        fn indexArray(ctx: *Context, node: *const Node, item: Item, sink: *const Sink) Error!bool {
            const array = tagOf(item) == .array;
            var size: i64 = 1;
            if (array) {
                size = @intCast(jsonb.countAt(item.bytes, item.at));
            } else if (!ctx.lax) {
                if (!ctx.ignore_structural) return fail(ctx, error.SqlJsonArrayNotFound, "jsonpath array accessor can only be applied to an array", .{});
                return false;
            }
            const saved = ctx.array_size;
            ctx.array_size = size;
            defer ctx.array_size = saved;
            var found = false;
            var subscript = node.a;
            while (subscript != none and !ctx.stopped) : (subscript = ctx.path.nodes[subscript].sibling) {
                const s = &ctx.path.nodes[subscript];
                var from = try arrayIndex(ctx, s.a, item);
                var to = if (s.b != none) try arrayIndex(ctx, s.b, item) else from;
                if (!ctx.ignore_structural and (from < 0 or from > to or to >= size)) return fail(ctx, error.InvalidSqlJsonSubscript, "jsonpath array subscript is out of bounds", .{});
                if (from < 0) from = 0;
                if (to >= size) to = size - 1;
                var index = from;
                while (index <= to and !ctx.stopped) : (index += 1) {
                    if (ctx.control) |control| try control.checkpoint();
                    found = try next(ctx, node, if (array) elementAt(item, index) else item, sink) or found;
                }
            }
            return found;
        }

        fn anyLevels(ctx: *Context, node: *const Node, item: Item, sink: *const Sink) Error!bool {
            var found = false;
            if (node.first == 0) {
                const saved = ctx.ignore_structural;
                ctx.ignore_structural = true;
                defer ctx.ignore_structural = saved;
                found = try next(ctx, node, item, sink);
                if (ctx.stopped) return found;
            }
            if (container(item)) found = try anyRecurse(ctx, node, item, 1, sink) or found;
            return found;
        }

        /// executeAnyItem: pre-order over the members at `level` and below.
        fn anyRecurse(ctx: *Context, node: *const Node, item: Item, level: u32, sink: *const Sink) Error!bool {
            try enter(ctx);
            defer ctx.depth -= 1;
            if (level > node.last) return false;
            var found = false;
            var members = jsonb.Members.init(item.bytes, item.at);
            while (members.next()) |member| {
                if (ctx.stopped) break;
                const value: Item = .{ .bytes = item.bytes, .at = member.value };
                const leaves_only = node.first == last_level and node.last == last_level;
                if (level >= node.first or (leaves_only and !container(value))) {
                    const saved = ctx.ignore_structural;
                    ctx.ignore_structural = true;
                    defer ctx.ignore_structural = saved;
                    found = try next(ctx, node, value, sink) or found;
                    if (ctx.stopped) break;
                }
                if (level < node.last and container(value)) found = try anyRecurse(ctx, node, value, level + 1, sink) or found;
            }
            return found;
        }

        fn filter(ctx: *Context, node: *const Node, item: Item, sink: *const Sink, unwrap: bool) Error!bool {
            if (unwrap and tagOf(item) == .array) {
                var found = false;
                var members = jsonb.Members.init(item.bytes, item.at);
                while (members.next()) |member| {
                    if (ctx.stopped) break;
                    found = try filter(ctx, node, .{ .bytes = item.bytes, .at = member.value }, sink, false) or found;
                }
                return found;
            }
            const saved = ctx.current;
            ctx.current = item;
            const state = boolean(ctx, node.a, item);
            ctx.current = saved;
            if ((try state) != .true_value) return false;
            return next(ctx, node, item, sink);
        }

        const Range = struct { start: usize, end: usize };

        const Collector = struct { ctx: *Context, unwrap: bool };

        fn push(ctx: *Context, item: Item) Error!void {
            if (ctx.item_len == ctx.items.len) return error.ProgramLimitExceeded;
            ctx.items[ctx.item_len] = item;
            ctx.item_len += 1;
        }

        fn collectEmit(raw: ?*anyopaque, emitted: Item) Error!bool {
            const collector: *Collector = @ptrCast(@alignCast(raw.?));
            const ctx = collector.ctx;
            var item = emitted;
            if (item.bytes.ptr == ctx.scratch.data().ptr) {
                const start = ctx.kept.len;
                try ctx.kept.append(item.bytes[item.at..][0..jsonb.sizeAt(item.bytes, item.at)]);
                item = .{ .bytes = ctx.kept.data(), .at = start, .dt = emitted.dt };
            }
            if (collector.unwrap and tagOf(item) == .array) {
                var members = jsonb.Members.init(item.bytes, item.at);
                while (members.next()) |member| try push(collector.ctx, .{ .bytes = item.bytes, .at = member.value });
            } else try push(collector.ctx, item);
            return false;
        }

        /// The items of `id` over `item` on the item stack (arrays unwrapped
        /// one level in lax mode when `unwrap`); the caller releases them.
        fn collect(ctx: *Context, id: u16, item: Item, unwrap: bool) Error!Range {
            const start = ctx.item_len;
            var collector: Collector = .{ .ctx = ctx, .unwrap = unwrap and ctx.lax };
            const sink: Sink = .{ .context = &collector, .emit = collectEmit };
            const saved = ctx.stopped;
            ctx.stopped = false;
            defer ctx.stopped = saved;
            _ = try execute(ctx, id, item, &sink);
            return .{ .start = start, .end = ctx.item_len };
        }

        fn stopEmit(_: ?*anyopaque, _: Item) Error!bool {
            return true;
        }

        fn arithmetic(ctx: *Context, node: *const Node, item: Item, sink: *const Sink) Error!bool {
            const at = mark(ctx);
            errdefer release(ctx, at);
            const left = try collect(ctx, node.a, item, true);
            const right = try collect(ctx, node.b, item, true);
            if (left.end - left.start != 1 or tagOf(ctx.items[left.start]) != .number)
                return fail(ctx, error.SingletonSqlJsonItemRequired, "left operand of jsonpath operator {s} is not a single numeric value", .{operatorName(node.kind)});
            if (right.end - right.start != 1 or tagOf(ctx.items[right.start]) != .number)
                return fail(ctx, error.SingletonSqlJsonItemRequired, "right operand of jsonpath operator {s} is not a single numeric value", .{operatorName(node.kind)});
            const a = numberOf(ctx.items[left.start]);
            const b = numberOf(ctx.items[right.start]);
            const numbers: Numbers = .hold(ctx);
            errdefer numbers.give();
            const value = switch (node.kind) {
                .add => try N.addIn(&a, &b, numbers.region),
                .sub => try N.subIn(&a, &b, numbers.region),
                .mul => try N.mulIn(&a, &b, numbers.region),
                .div => try N.divIn(&a, &b, numbers.region),
                else => try N.modIn(&a, &b, numbers.region),
            };
            release(ctx, at);
            const top = ctx.scratch.len;
            defer ctx.scratch.len = top;
            const result = try numberItem(ctx, &value);
            numbers.give();
            return next(ctx, node, result, sink);
        }

        const Unary = struct { ctx: *Context, node: *const Node, sink: *const Sink, found: bool = false };

        fn unaryApply(unary: *Unary, operand: Item) Error!void {
            const ctx = unary.ctx;
            if (tagOf(operand) != .number and ctx.discard_results and unary.node.next == none and unary.node == &ctx.path.nodes[ctx.path.root]) return;
            if (tagOf(operand) != .number) return fail(ctx, error.SqlJsonNumberNotFound, "operand of unary jsonpath operator {s} is not a numeric value", .{if (unary.node.kind == .plus) "+" else "-"});
            if (unary.node.kind == .plus) {
                unary.found = try next(ctx, unary.node, operand, unary.sink) or unary.found;
                return;
            }
            const value = N.negate(numberOf(operand));
            const top = ctx.scratch.len;
            defer ctx.scratch.len = top;
            unary.found = try next(ctx, unary.node, try numberItem(ctx, &value), unary.sink) or unary.found;
        }

        fn unaryEmit(raw: ?*anyopaque, item: Item) Error!bool {
            const unary: *Unary = @ptrCast(@alignCast(raw.?));
            if (unary.ctx.lax and tagOf(item) == .array) {
                var members = jsonb.Members.init(item.bytes, item.at);
                while (members.next()) |member| {
                    if (unary.ctx.stopped) break;
                    try unaryApply(unary, .{ .bytes = item.bytes, .at = member.value });
                }
            } else try unaryApply(unary, item);
            return unary.ctx.stopped;
        }

        /// Unary + / -: every (lax-unwrapped) operand item must be numeric
        /// (2203B); results stream to the next accessor.
        fn unaryArithmetic(ctx: *Context, node: *const Node, item: Item, sink: *const Sink) Error!bool {
            var unary: Unary = .{ .ctx = ctx, .node = node, .sink = sink };
            const inner: Sink = .{ .context = &unary, .emit = unaryEmit };
            _ = try execute(ctx, node.a, item, &inner);
            return unary.found;
        }

        fn method(ctx: *Context, node: *const Node, item: Item, sink: *const Sink, unwrap: bool) Error!bool {
            const tag = tagOf(item);
            switch (node.method) {
                .type => {
                    const at = ctx.scratch.len;
                    defer ctx.scratch.len = at;
                    if (item.dt.kind) |kind| return next(ctx, node, try stringItem(ctx, switch (kind) {
                        .date => "date",
                        .time => "time without time zone",
                        .timetz => "time with time zone",
                        .timestamp => "timestamp without time zone",
                        .timestamptz => "timestamp with time zone",
                    }), sink);
                    const name: []const u8 = switch (tag) {
                        .null_value => "null",
                        .false_value, .true_value => "boolean",
                        .number => "number",
                        .string => "string",
                        .array => "array",
                        .object => "object",
                    };
                    return next(ctx, node, try stringItem(ctx, name), sink);
                },
                .size => {
                    var size: i64 = 1;
                    if (tag == .array) {
                        size = @intCast(jsonb.countAt(item.bytes, item.at));
                    } else if (!ctx.lax) {
                        if (!ctx.ignore_structural) return methodFail(ctx, error.SqlJsonArrayNotFound, .size, "an array");
                        return false;
                    }
                    const at = ctx.scratch.len;
                    defer ctx.scratch.len = at;
                    const value = N.fromInt(size);
                    return next(ctx, node, try numberItem(ctx, &value), sink);
                },
                .datetime, .date, .time, .time_tz, .timestamp, .timestamp_tz => if (!(unwrap and tag == .array)) return datetimeMethod(ctx, node, item, sink),
                .keyvalue => if (!(unwrap and tag == .array)) return keyValue(ctx, node, item, sink),
                else => {},
            }
            if (unwrap and tag == .array) {
                var found = false;
                var members = jsonb.Members.init(item.bytes, item.at);
                while (members.next()) |member| {
                    if (ctx.stopped) break;
                    found = try method(ctx, node, .{ .bytes = item.bytes, .at = member.value }, sink, false) or found;
                }
                return found;
            }
            const at = ctx.scratch.len;
            defer ctx.scratch.len = at;
            var result = item;
            switch (node.method) {
                .abs, .floor, .ceiling => {
                    if (tag != .number) return methodFail(ctx, error.NonNumericSqlJsonItem, node.method, "a numeric value");
                    const value = numberOf(item);
                    const numbers: Numbers = .hold(ctx);
                    defer numbers.give();
                    const computed = switch (node.method) {
                        .abs => N.absolute(&value),
                        .floor => try N.directedIntegerIn(&value, false, numbers.region),
                        else => try N.directedIntegerIn(&value, true, numbers.region),
                    };
                    result = try numberItem(ctx, &computed);
                },
                .double => {
                    var buffer: [numeric.format_bytes]u8 = undefined;
                    const text = switch (tag) {
                        .number => try numberText(ctx, item, &buffer),
                        .string => stringOf(item),
                        else => return methodFail(ctx, error.NonNumericSqlJsonItem, .double, "a string or numeric value"),
                    };
                    const double = float_text.parse(f64, text) catch return argumentFail(ctx, .double, text, "double precision");
                    if (double != double or float_text.isInf(double)) return nanFail(ctx, .double);
                    if (tag == .string) {
                        const converted = try Io.cast(.{ .float8 = double }, .float8, .numeric, -1, ctx.session);
                        result = try numberItem(ctx, &converted.numeric);
                    }
                },
                .number, .decimal => {
                    const numbers: Numbers = .hold(ctx);
                    defer numbers.give();
                    var value: numeric.Numeric = undefined;
                    var buffer: [numeric.format_bytes]u8 = undefined;
                    var text: []const u8 = "";
                    switch (tag) {
                        .number => {
                            value = numberOf(item);
                            text = try numberText(ctx, item, &buffer);
                        },
                        .string => {
                            text = stringOf(item);
                            value = N.parseIn(text, numbers.region) catch |err| return if (err == error.NumericCapacity) err else argumentFail(ctx, node.method, text, "numeric");
                            if (value.special != .finite) return nanFail(ctx, node.method);
                        },
                        else => return methodFail(ctx, error.NonNumericSqlJsonItem, node.method, "a string or numeric value"),
                    }
                    if (node.method == .decimal and node.a != none) {
                        const int4_low: i64 = -2147483648;
                        const int4_high: i64 = 2147483647;
                        const precision = N.parse(ctx.path.bytes(&ctx.path.nodes[node.a])) catch return error.InvalidParameterValue;
                        const p = N.toInt(&precision, int4_low, int4_high) catch
                            return fail(ctx, error.NonNumericSqlJsonItem, "precision of jsonpath item method .{s}() is out of range for type integer", .{method_names[@intFromEnum(node.method)]});
                        var s: i64 = 0;
                        if (node.b != none) {
                            const scale_value = N.parse(ctx.path.bytes(&ctx.path.nodes[node.b])) catch return error.InvalidParameterValue;
                            s = N.toInt(&scale_value, int4_low, int4_high) catch
                                return fail(ctx, error.NonNumericSqlJsonItem, "scale of jsonpath item method .{s}() is out of range for type integer", .{method_names[@intFromEnum(node.method)]});
                        }
                        // make_numeric_typmod_safe (22023; a silent call
                        // suppresses it).
                        if (p < 1 or p > 1000) return typmodFail(ctx, "NUMERIC precision {d} must be between 1 and 1000", p);
                        if (s < -1000 or s > 1000) return typmodFail(ctx, "NUMERIC scale {d} must be between -1000 and 1000", s);
                        const typmod = N.encodeTypmod(@intCast(p), @intCast(s)) catch return error.InvalidParameterValue;
                        value = N.applyTypmodIn(&value, typmod, numbers.region) catch |err| return if (err == error.NumericCapacity) err else argumentFail(ctx, node.method, text, "numeric");
                    }
                    result = try numberItem(ctx, &value);
                },
                .integer, .bigint => {
                    const low: i64 = if (node.method == .integer) -2147483648 else -9223372036854775808;
                    const high: i64 = if (node.method == .integer) 2147483647 else 9223372036854775807;
                    const type_name: []const u8 = if (node.method == .integer) "integer" else "bigint";
                    var buffer: [numeric.format_bytes]u8 = undefined;
                    const whole: i64 = switch (tag) {
                        .number => blk: {
                            const value = numberOf(item);
                            break :blk N.toInt(&value, low, high) catch return argumentFail(ctx, node.method, try numberText(ctx, item, &buffer), type_name);
                        },
                        .string => expr_module.parseInteger(stringOf(item), if (node.method == .integer) .int4 else .int8) catch return argumentFail(ctx, node.method, stringOf(item), type_name),
                        else => return methodFail(ctx, error.NonNumericSqlJsonItem, node.method, "a string or numeric value"),
                    };
                    const value = N.fromInt(whole);
                    result = try numberItem(ctx, &value);
                },
                .string => {
                    var buffer: [numeric.format_bytes]u8 = undefined;
                    const text: []const u8 = switch (tag) {
                        .number => try numberText(ctx, item, &buffer),
                        .string => stringOf(item),
                        .true_value => "true",
                        .false_value => "false",
                        else => return methodFail(ctx, error.NonNumericSqlJsonItem, .string, "a boolean, string, numeric, or datetime value"),
                    };
                    result = try stringItem(ctx, text);
                },
                .boolean => {
                    var buffer: [numeric.format_bytes]u8 = undefined;
                    const truth: bool = switch (tag) {
                        .true_value => true,
                        .false_value => false,
                        .number => blk: {
                            // int4in of numeric_out's text.
                            const text = try numberText(ctx, item, &buffer);
                            const whole = expr_module.parseInteger(text, .int4) catch return argumentFail(ctx, .boolean, text, "boolean");
                            break :blk whole != 0;
                        },
                        .string => expr_module.parseBoolean(stringOf(item)) catch return argumentFail(ctx, .boolean, stringOf(item), "boolean"),
                        else => return methodFail(ctx, error.NonNumericSqlJsonItem, .boolean, "a boolean, string, or numeric value"),
                    };
                    result = try tagItem(ctx, if (truth) .true_value else .false_value);
                },
                else => return error.UnsupportedStatement,
            }
            return next(ctx, node, result, sink);
        }

        /// The ISO formats .datetime() and the typed methods try in order
        /// (jsonpath_exec.c executeDateTimeMethod).
        const iso_formats = [_][]const u8{
            "yyyy-mm-dd",                     "HH24:MI:SS.USTZ",                  "HH24:MI:SSTZ",
            "HH24:MI:SS.US",                  "HH24:MI:SS",                       "yyyy-mm-dd HH24:MI:SS.USTZ",
            "yyyy-mm-dd HH24:MI:SSTZ",        "yyyy-mm-dd\"T\"HH24:MI:SS.USTZ", "yyyy-mm-dd\"T\"HH24:MI:SSTZ",
            "yyyy-mm-dd HH24:MI:SS.US",       "yyyy-mm-dd HH24:MI:SS",            "yyyy-mm-dd\"T\"HH24:MI:SS.US",
            "yyyy-mm-dd\"T\"HH24:MI:SS",
        };

        /// checkTimezoneIsUsedForCast: a conversion that needs the session
        /// time zone is 0A000 outside the *_tz functions.
        fn needsZone(ctx: *const Context, from: []const u8, to: []const u8) Error!void {
            if (ctx.use_tz) return;
            if (ctx.session.report) |report| _ = report.begin(error.UnsupportedStatement).message("cannot convert value from {s} to {s} without time zone usage", .{ from, to })
                .hint("Use *_tz() function for time zone support.", .{});
            return error.UnsupportedStatement;
        }

        /// A datetime method's input its formats do not fit (22031, as
        /// PostgreSQL's executeDateTimeMethod words it).
        fn formatFail(ctx: *const Context, name: []const u8, text: []const u8) Error {
            return fail(ctx, error.InvalidArgumentForSqlJsonDatetimeFunction, "{s} format is not recognized: \"{s}\"", .{ name, text });
        }

        /// Seconds west of UTC the session zone has at local time `local`.
        fn sessionWest(ctx: *const Context, local: i64) Error!i32 {
            const utc = try temporal.toUtc(&ctx.session.zone, local);
            return @intCast(@divFloor(utc - local, temporal.usecs_per_second));
        }

        /// .datetime([template]), .date(), .time([p]), .time_tz([p]),
        /// .timestamp([p]) and .timestamp_tz([p]) of a string: the value
        /// in its best fitting type, converted to the method's type.
        fn datetimeMethod(ctx: *Context, node: *const Node, item: Item, sink: *const Sink) Error!bool {
            if (tagOf(item) != .string or item.dt.kind != null) return methodFail(ctx, error.InvalidArgumentForSqlJsonDatetimeFunction, node.method, "a string");
            const name = method_names[@intFromEnum(node.method)];
            const text = stringOf(item);
            var precision: i32 = -1;
            var requested: i64 = -1;
            var parsed: formats.Datetime = undefined;
            if (node.method == .datetime and node.a != none) {
                parsed = try formats.parseDatetimeReported(text, ctx.path.bytes(&ctx.path.nodes[node.a]), ctx.control, ctx.session.report);
            } else {
                if (node.method != .datetime and node.method != .date and node.a != none) {
                    const value = N.parse(ctx.path.bytes(&ctx.path.nodes[node.a])) catch return error.InvalidArgumentForSqlJsonDatetimeFunction;
                    const whole = N.toInt(&value, -2147483648, 2147483647) catch
                        return fail(ctx, error.InvalidArgumentForSqlJsonDatetimeFunction, "time precision of jsonpath item method .{s}() is out of range for type integer", .{name});
                    if (whole < 0) return error.InvalidParameterValue;
                    // Above 6 is reduced to 6 (anytime_typmod_check warns
                    // once the value is converted).
                    precision = @intCast(@min(whole, 6));
                    requested = whole;
                }
                var found = false;
                for (iso_formats) |format| {
                    parsed = formats.parseDatetime(text, format, ctx.control) catch |err| switch (err) {
                        // This format does not fit: try the next one.
                        error.InvalidDatetimeFormat, error.DatetimeFieldOverflow, error.InvalidTimeZoneDisplacement => continue,
                        else => return err,
                    };
                    found = true;
                    break;
                }
                if (!found) {
                    if (node.method != .datetime) return formatFail(ctx, name, text);
                    if (ctx.session.report) |report| _ = report.begin(error.InvalidArgumentForSqlJsonDatetimeFunction).message("datetime format is not recognized: \"{s}\"", .{text})
                        .hint("Use a datetime template argument to specify the input data format.", .{});
                    return error.InvalidArgumentForSqlJsonDatetimeFunction;
                }
            }
            var result: Datetime = .{ .kind = parsed.kind, .value = parsed.value, .tz = parsed.tz };
            switch (node.method) {
                .date => switch (parsed.kind) {
                    .date => {},
                    .time, .timetz => return formatFail(ctx, name, text),
                    .timestamp => result.value = @divFloor(parsed.value, temporal.usecs_per_day),
                    .timestamptz => {
                        try needsZone(ctx, "timestamptz", "date");
                        result.value = @divFloor(temporal.toLocal(&ctx.session.zone, parsed.value), temporal.usecs_per_day);
                    },
                },
                .time => switch (parsed.kind) {
                    .date => return formatFail(ctx, name, text),
                    .time => {},
                    .timetz => try needsZone(ctx, "timetz", "time"),
                    .timestamp => result.value = @mod(parsed.value, temporal.usecs_per_day),
                    .timestamptz => {
                        try needsZone(ctx, "timestamptz", "time");
                        result.value = @mod(temporal.toLocal(&ctx.session.zone, parsed.value), temporal.usecs_per_day);
                    },
                },
                .time_tz => switch (parsed.kind) {
                    .date, .timestamp => return formatFail(ctx, name, text),
                    .time => {
                        try needsZone(ctx, "time", "timetz");
                        const now = ctx.session.transaction_us orelse ctx.session.statement_us orelse 0;
                        const today = @divFloor(temporal.toLocal(&ctx.session.zone, now), temporal.usecs_per_day);
                        result.tz = try sessionWest(ctx, today * temporal.usecs_per_day + parsed.value);
                    },
                    .timetz => {},
                    .timestamptz => {
                        // timestamptz_timetz: the session zone's local time.
                        const local = temporal.toLocal(&ctx.session.zone, parsed.value);
                        result.value = @mod(local, temporal.usecs_per_day);
                        result.tz = @intCast(@divFloor(parsed.value - local, temporal.usecs_per_second));
                    },
                },
                .timestamp => switch (parsed.kind) {
                    .date => result.value = try temporal.dateToTimestamp(@intCast(parsed.value)),
                    .time, .timetz => return formatFail(ctx, name, text),
                    .timestamp => {},
                    .timestamptz => {
                        try needsZone(ctx, "timestamptz", "timestamp");
                        result.value = temporal.toLocal(&ctx.session.zone, parsed.value);
                    },
                },
                .timestamp_tz => switch (parsed.kind) {
                    .date => {
                        try needsZone(ctx, "date", "timestamptz");
                        const local = try temporal.dateToTimestamp(@intCast(parsed.value));
                        result.tz = try sessionWest(ctx, local);
                        result.value = local + @as(i64, result.tz) * temporal.usecs_per_second;
                    },
                    .time, .timetz => return formatFail(ctx, name, text),
                    .timestamp => {
                        try needsZone(ctx, "timestamp", "timestamptz");
                        result.tz = try sessionWest(ctx, parsed.value);
                        result.value = parsed.value + @as(i64, result.tz) * temporal.usecs_per_second;
                    },
                    .timestamptz => {},
                },
                else => {},
            }
            if (node.method != .datetime) result.kind = switch (node.method) {
                .date => .date,
                .time => .time,
                .time_tz => .timetz,
                .timestamp => .timestamp,
                else => .timestamptz,
            };
            if (requested > 6) precisionWarning(ctx, result.kind.?, requested);
            if (precision >= 0) switch (result.kind.?) {
                .time, .timetz => result.value = formats.roundTime(result.value, precision),
                .timestamp, .timestamptz => result.value = temporal.roundTimestamp(result.value, precision),
                .date => {},
            };
            if (result.kind.? == .timestamp or result.kind.? == .timestamptz) {
                if (!temporal.validTimestamp(result.value)) return error.DatetimeFieldOverflow;
            }
            var buffer: [64]u8 = undefined;
            const shown = temporal.formatXsd(@intFromEnum(result.kind.?), result.value, result.tz, &buffer);
            const at = ctx.scratch.len;
            defer ctx.scratch.len = at;
            var out = try stringItem(ctx, shown);
            out.dt = result;
            return next(ctx, node, out, sink);
        }

        /// anytime_typmod_check / anytimestamp_typmod_check's WARNING for a
        /// precision above 6, sent through the engine as the value is
        /// converted.
        fn precisionWarning(ctx: *const Context, kind: formats.DatetimeKind, requested: i64) void {
            if (ctx.quiet) return;
            const hook = ctx.session.engine orelse return;
            const head: []const u8 = switch (kind) {
                .time, .timetz => "TIME",
                .timestamp, .timestamptz => "TIMESTAMP",
                .date => return,
            };
            const tail: []const u8 = if (kind == .timetz or kind == .timestamptz) " WITH TIME ZONE" else "";
            var buffer: [96]u8 = undefined;
            const message = std.fmt.bufPrint(&buffer, "{s}({d}){s} precision reduced to maximum allowed, 6", .{ head, requested, tail }) catch return;
            var empty: [0]u8 = undefined;
            // flags 1: a WARNING, 22023 (ERRCODE_INVALID_PARAMETER_VALUE).
            _ = hook.call(hook.ptr, .notice, message, "22023", 0, 0, 1, &empty) catch {};
        }

        /// compareDatetime: date / timestamp / timestamptz compare with each
        /// other and time / timetz with each other (conversions that need
        /// the session zone are 0A000 outside the *_tz functions); a
        /// datetime against anything else is unknown (NULL is false).
        fn compareDatetimes(ctx: *const Context, op: Kind, a: Item, b: Item) Error!Tri {
            const x = a.dt.kind orelse return if (classOf(a) == .null_value) (if (op == .ne) .true_value else .false_value) else .unknown;
            const y = b.dt.kind orelse return if (classOf(b) == .null_value) (if (op == .ne) .true_value else .false_value) else .unknown;
            const dated_x = x == .date or x == .timestamp or x == .timestamptz;
            const dated_y = y == .date or y == .timestamp or y == .timestamptz;
            if (dated_x != dated_y) return .unknown;
            var order: i8 = 0;
            if (dated_x) {
                // Each side as UTC-comparable microseconds.
                const left = try instant(ctx, x, a.dt, y);
                const right = try instant(ctx, y, b.dt, x);
                order = if (left < right) -1 else if (left > right) 1 else 0;
            } else {
                var p: time_of_day.TimeTz = .{ .us = a.dt.value, .zone = a.dt.tz };
                var q: time_of_day.TimeTz = .{ .us = b.dt.value, .zone = b.dt.tz };
                if (x == .time and y == .time) {
                    order = if (p.us < q.us) -1 else if (p.us > q.us) 1 else 0;
                } else {
                    if (x == .time) p.zone = try timeZoneOf(ctx, p.us);
                    if (y == .time) q.zone = try timeZoneOf(ctx, q.us);
                    order = time_of_day.compareTimeTz(p, q);
                }
            }
            const result = switch (op) {
                .eq => order == 0,
                .ne => order != 0,
                .lt => order < 0,
                .gt => order > 0,
                .le => order <= 0,
                else => order >= 0,
            };
            return if (result) .true_value else .false_value;
        }

        /// time -> timetz in the session zone (castTimeToTimeTz).
        fn timeZoneOf(ctx: *const Context, us: i64) Error!i32 {
            try needsZone(ctx, "time", "timetz");
            const now = ctx.session.transaction_us orelse ctx.session.statement_us orelse 0;
            const today = @divFloor(temporal.toLocal(&ctx.session.zone, now), temporal.usecs_per_day);
            return sessionWest(ctx, today * temporal.usecs_per_day + us);
        }

        /// A dated value for comparison with `other`: dates and timestamps
        /// stay local unless the other side is a timestamptz.
        fn instant(ctx: *const Context, kind: formats.DatetimeKind, value: Datetime, other: formats.DatetimeKind) Error!i64 {
            const local: i64 = switch (kind) {
                // date2timestamp_opt_overflow: a date beyond the timestamp
                // range compares as an infinity (round 11 json).
                .date => temporal.dateToTimestamp(@intCast(value.value)) catch |err| switch (err) {
                    error.DatetimeFieldOverflow, error.IntegerOverflow => return if (value.value > 0) temporal.timestamp_no_end else temporal.timestamp_no_begin,
                    else => return err,
                },
                .timestamp => value.value,
                else => return value.value,
            };
            if (other != .timestamptz) return local;
            try needsZone(ctx, if (kind == .date) "date" else "timestamp", "timestamptz");
            return temporal.toUtc(&ctx.session.zone, local);
        }

        /// executeKeyValueMethod: one {"id", "key", "value"} object per
        /// member, in key order; the id is the object's offset in
        /// PostgreSQL's binary JSONB layout of its base object plus the
        /// base object's id times 10^10. Each generated object is a new
        /// base object.
        fn keyValue(ctx: *Context, node: *const Node, item: Item, sink: *const Sink) Error!bool {
            if (tagOf(item) != .object) return methodFail(ctx, error.SqlJsonObjectNotFound, .keyvalue, "an object");
            if (jsonb.countAt(item.bytes, item.at) == 0) return false;
            var offset: i64 = 0;
            if (item.bytes.ptr == ctx.base_bytes.ptr) offset = layoutOffset(item.bytes, ctx.base_at, item.at) orelse 0;
            const id = offset + ctx.base_id * 10000000000;
            var found = false;
            var members = jsonb.Members.init(item.bytes, item.at);
            while (members.next()) |member| {
                if (ctx.stopped) break;
                found = true;
                const at = ctx.scratch.len;
                defer ctx.scratch.len = at;
                const header = try J.beginContainer(&ctx.scratch, true);
                try J.writeKey(&ctx.scratch, "id");
                const id_value = N.fromInt(id);
                try J.writeNumber(&ctx.scratch, &id_value);
                try J.writeKey(&ctx.scratch, "key");
                try J.writeString(&ctx.scratch, member.key);
                try J.writeKey(&ctx.scratch, "value");
                try ctx.scratch.append(item.bytes[member.value..][0..jsonb.sizeAt(item.bytes, member.value)]);
                try J.endContainer(&ctx.scratch, header, 3);
                const generated = scratchItem(ctx, header);
                const saved = .{ ctx.base_bytes, ctx.base_at, ctx.base_id };
                ctx.base_bytes = generated.bytes;
                ctx.base_at = header;
                ctx.base_id = ctx.next_object_id;
                ctx.next_object_id += 1;
                defer {
                    ctx.base_bytes = saved[0];
                    ctx.base_at = saved[1];
                    ctx.base_id = saved[2];
                }
                _ = try next(ctx, node, generated, sink);
            }
            return found;
        }

        fn align4(position: usize) usize {
            return (position + 3) & ~@as(usize, 3);
        }

        /// The size of a numeric datum in PostgreSQL's JSONB (make_result:
        /// base-10000 digits without leading or trailing zero digits, the
        /// short header when dscale and weight allow it).
        fn numericSize(value: *const numeric.Numeric) usize {
            if (value.long) {
                const groups = N.Groups.of(value);
                const short = value.dscale <= 63 and groups.weight <= 63 and groups.weight >= -64;
                return (if (short) @as(usize, 6) else 8) + 2 * groups.count();
            }
            var buffer: [numeric.format_bytes]u8 = undefined;
            const text = N.format(value, &buffer) catch unreachable;
            var start: usize = 0;
            if (start < text.len and text[start] == '-') start += 1;
            var point = start;
            while (point < text.len and text[point] != '.') point += 1;
            var integer = text[start..point];
            const fraction = if (point < text.len) text[point + 1 ..] else text[0..0];
            while (integer.len > 0 and integer[0] == '0') integer = integer[1..];
            const integer_chunks = (integer.len + 3) / 4;
            const fraction_chunks = (fraction.len + 3) / 4;
            // Chunk k (0-based from the left) of the integer part, left-padded.
            var digits: usize = 0;
            var first: ?usize = null;
            var last: usize = 0;
            for (0..integer_chunks + fraction_chunks) |k| {
                var zero = true;
                for (0..4) |d| {
                    const byte: u8 = if (k < integer_chunks) blk: {
                        const pad = integer_chunks * 4 - integer.len;
                        const index = k * 4 + d;
                        break :blk if (index < pad) '0' else integer[index - pad];
                    } else blk: {
                        const index = (k - integer_chunks) * 4 + d;
                        break :blk if (index < fraction.len) fraction[index] else '0';
                    };
                    if (byte != '0') zero = false;
                }
                if (!zero) {
                    if (first == null) first = k;
                    last = k;
                }
            }
            var weight: i64 = 0;
            if (first) |leading| {
                digits = last - leading + 1;
                weight = @as(i64, @intCast(integer_chunks)) - 1 - @as(i64, @intCast(leading));
            }
            const short = fraction.len <= 63 and weight <= 63 and weight >= -64;
            return (if (short) @as(usize, 6) else 8) + 2 * digits;
        }

        /// PostgreSQL's binary JSONB layout (convertJsonbValue) of the
        /// container at `root`: the offset of the container at `target`
        /// from it, or null.
        fn layoutOffset(bytes: []const u8, root: usize, target: usize) ?i64 {
            var position: usize = 4;
            return layoutWalk(bytes, root, target, &position, align4(4));
        }

        fn layoutWalk(bytes: []const u8, at: usize, target: usize, position: *usize, base: usize) ?i64 {
            switch (@as(Tag, @enumFromInt(bytes[at]))) {
                .object, .array => |tag| {
                    position.* = align4(position.*);
                    if (at == target) return @intCast(position.* - base);
                    const count = jsonb.countAt(bytes, at);
                    position.* += 4 + 4 * (if (tag == .object) 2 * count else count);
                    if (tag == .object) {
                        var keys = jsonb.Members.init(bytes, at);
                        while (keys.next()) |member| position.* += member.key.len;
                    }
                    var members = jsonb.Members.init(bytes, at);
                    while (members.next()) |member| {
                        if (layoutWalk(bytes, member.value, target, position, base)) |found| return found;
                    }
                },
                .string => position.* += jsonb.stringAt(bytes, at).len,
                .number => {
                    position.* = align4(position.*);
                    const number = jsonb.numberAt(bytes, at);
                    position.* += numericSize(&number);
                },
                else => {},
            }
            return null;
        }

        // ---- predicates -----------------------------------------------------

        fn boolean(ctx: *Context, id: u16, item: Item) Error!Tri {
            try enter(ctx);
            defer ctx.depth -= 1;
            const node = &ctx.path.nodes[id];
            switch (node.kind) {
                .and_op => {
                    const left = try boolean(ctx, node.a, item);
                    if (left == .false_value) return .false_value;
                    const right = try boolean(ctx, node.b, item);
                    return if (right == .true_value) left else right;
                },
                .or_op => {
                    const left = try boolean(ctx, node.a, item);
                    if (left == .true_value) return .true_value;
                    const right = try boolean(ctx, node.b, item);
                    return if (right == .false_value) left else right;
                },
                .not_op => return switch (try boolean(ctx, node.a, item)) {
                    .true_value => .false_value,
                    .false_value => .true_value,
                    .unknown => .unknown,
                },
                .is_unknown => return if ((try boolean(ctx, node.a, item)) == .unknown) .true_value else .false_value,
                .eq, .ne, .lt, .le, .gt, .ge, .starts_with => return predicate(ctx, node, item),
                .like_regex => return likeRegex(ctx, node, item),
                .exists => {
                    const at = mark(ctx);
                    defer release(ctx, at);
                    if (!ctx.lax) {
                        // Strict: the complete sequence, so errors surface.
                        const range = collect(ctx, node.a, item, false) catch |err| return if (suppressible(err)) .unknown else err;
                        return if (range.end == range.start) .false_value else .true_value;
                    }
                    const sink: Sink = .{ .emit = stopEmit };
                    const saved = ctx.stopped;
                    ctx.stopped = false;
                    defer ctx.stopped = saved;
                    const found = execute(ctx, node.a, item, &sink) catch |err| return if (suppressible(err)) .unknown else err;
                    return if (found) .true_value else .false_value;
                },
                else => return error.Syntax,
            }
        }

        /// executePredicate: every (left, right) pair; lax stops at the
        /// first true, strict needs every pair free of errors.
        fn predicate(ctx: *Context, node: *const Node, item: Item) Error!Tri {
            const at = mark(ctx);
            defer release(ctx, at);
            const left = collect(ctx, node.a, item, true) catch |err| return if (suppressible(err)) .unknown else err;
            const right = collect(ctx, node.b, item, node.kind != .starts_with) catch |err| return if (suppressible(err)) .unknown else err;
            var found = false;
            var failed = false;
            for (left.start..left.end) |l| {
                for (right.start..right.end) |r| {
                    if (ctx.control) |control| try control.checkpoint();
                    const result = if (node.kind == .starts_with) startsWith(ctx.items[l], ctx.items[r]) else if (ctx.items[l].dt.kind != null or ctx.items[r].dt.kind != null)
                        try compareDatetimes(ctx, node.kind, ctx.items[l], ctx.items[r])
                    else
                        compareItems(node.kind, ctx.items[l], ctx.items[r]);
                    switch (result) {
                        .unknown => {
                            if (!ctx.lax) return .unknown;
                            failed = true;
                        },
                        .true_value => {
                            if (ctx.lax) return .true_value;
                            found = true;
                        },
                        .false_value => {},
                    }
                }
            }
            if (found) return .true_value;
            if (failed) return .unknown;
            return .false_value;
        }

        /// executeLikeRegex over every left item (lax: the first match is
        /// true; strict: every item must be a string). Flags as
        /// jspConvertRegexFlags maps them: i case-insensitive, q literal,
        /// otherwise `.` stops at newlines unless s, m anchors at them, and
        /// x is 0A000.
        fn regexFlags(bits: u8) regex.Flags {
            var flags: regex.Flags = .{ .icase = bits & 1 != 0 };
            if (bits & 16 != 0) {
                flags.quote = true;
                flags.ere = true;
                flags.bre = true;
            } else {
                flags.nlstop = bits & 2 == 0;
                flags.nlanch = bits & 4 != 0;
            }
            return flags;
        }

        /// makeItemLikeRegex: jsonpath_in compiles every like_regex
        /// pattern, so a malformed one is an input error (2201B); returns
        /// the first malformed pattern's reason.
        fn checkRegexes(path: *const P) ?regex.Reason {
            for (path.nodes[0..path.len]) |*node| {
                if (node.kind != .like_regex) continue;
                var re: regex.Regex(config.regex_states) = .{};
                re.compile(path.bytes(node), regexFlags(node.flags), config.expr_depth) catch |err| {
                    if (err == error.InvalidRegularExpression) return re.reason;
                };
            }
            return null;
        }

        /// The reason a parsed path's like_regex pattern is malformed.
        pub noinline fn regexReason(text: []const u8) ?regex.Reason {
            var path: P = undefined;
            path.parse(text, null) catch return null;
            return checkRegexes(&path);
        }

        fn likeRegex(ctx: *Context, node: *const Node, item: Item) Error!Tri {
            if (node.flags & 16 == 0 and node.flags & 8 != 0) return error.UnsupportedStatement;
            var matcher: regex.Matcher(config.regex_states, config.text_bytes) = .{};
            try matcher.compile(ctx.path.bytes(node), regexFlags(node.flags), config.expr_depth);
            const at = mark(ctx);
            defer release(ctx, at);
            const left = collect(ctx, node.a, item, true) catch |err| return if (suppressible(err)) .unknown else err;
            var found = false;
            var failed = false;
            for (left.start..left.end) |l| {
                if (ctx.control) |control| try control.checkpoint();
                const candidate = ctx.items[l];
                if (tagOf(candidate) != .string or candidate.dt.kind != null) {
                    if (!ctx.lax) return .unknown;
                    failed = true;
                    continue;
                }
                if (try matcher.search(stringOf(candidate), ctx.control)) {
                    if (ctx.lax) return .true_value;
                    found = true;
                }
            }
            if (found) return .true_value;
            if (failed) return .unknown;
            return .false_value;
        }

        fn startsWith(whole: Item, initial: Item) Tri {
            if (tagOf(whole) != .string or tagOf(initial) != .string or whole.dt.kind != null or initial.dt.kind != null) return .unknown;
            const text = stringOf(whole);
            const prefix = stringOf(initial);
            return if (text.len >= prefix.len and types.same(text[0..prefix.len], prefix)) .true_value else .false_value;
        }

        const Class = enum { null_value, boolean, number, string, container };

        fn classOf(item: Item) Class {
            return switch (tagOf(item)) {
                .null_value => .null_value,
                .false_value, .true_value => .boolean,
                .number => .number,
                .string => .string,
                .array, .object => .container,
            };
        }

        /// compareItems: NULL against a non-NULL is false (true for !=),
        /// other mixed or container operands are unknown; strings compare
        /// bytewise (UTF-8 code point order).
        fn compareItems(op: Kind, a: Item, b: Item) Tri {
            const x = classOf(a);
            const y = classOf(b);
            if (x != y) {
                if (x == .null_value or y == .null_value) return if (op == .ne) .true_value else .false_value;
                return .unknown;
            }
            const order: i8 = switch (x) {
                .null_value => 0,
                .boolean => blk: {
                    const p = tagOf(a) == .true_value;
                    const q = tagOf(b) == .true_value;
                    break :blk if (p == q) 0 else if (p) 1 else -1;
                },
                .number => blk: {
                    const p = numberOf(a);
                    const q = numberOf(b);
                    break :blk numeric.compareValues(&p, &q);
                },
                .string => types.bytesOrder(stringOf(a), stringOf(b)),
                .container => return .unknown,
            };
            const result = switch (op) {
                .eq => order == 0,
                .ne => order != 0,
                .lt => order < 0,
                .gt => order > 0,
                .le => order <= 0,
                else => order >= 0,
            };
            return if (result) .true_value else .false_value;
        }
    };
}
