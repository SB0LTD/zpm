//! MySQL function calls as PostgreSQL text (dialect-only): a table of
//! templates for plain functions, and the calls with a grammar of their own
//! (CAST, TRIM, EXTRACT, GROUP_CONCAT, JSON paths, window functions).
const std = @import("std");
const types = @import("types.sig");
const lexer = @import("mysql_lexer.sig");
const functions = @import("mysql_functions.sig");
const dates = @import("mysql_datetime.sig");
const model = @import("mysql_types.sig");
const session_module = @import("mysql_session.sig");
const translate = @import("mysql_translate.sig");

const Translator = translate.Translator;
const Expr = translate.Expr;
const Ty = model.Ty;
const Class = model.Class;
const Error = types.Error;
const eql = std.ascii.eqlIgnoreCase;

const capacity = translate.argument_capacity;

const Arguments = struct {
    exprs: [capacity]Expr = undefined,
    ends: [capacity]usize = undefined,
    /// First token of each.
    tokens: [capacity]usize = undefined,
    count: usize = 0,
};

/// A function that is a template over its converted arguments. `args` has
/// one letter for each argument (the last repeats): r as is, a any (a
/// parameter is text), n number, N numeric, f float, i integer, t text,
/// s text or bytes, c case-folded text, b boolean, d date, D datetime,
/// Z timestamp, e date part source, w the same or a time, h HEX source, j
/// JSON document, J JSON value, x bytes. `$1`..`$9` are the arguments, `$*` all of them.
const Rule = struct {
    name: []const u8,
    min: u8,
    max: u8,
    args: []const u8,
    text: []const u8,
    class: Class,
    scale: i8 = -1,
};

fn rule(name: []const u8, min: u8, max: u8, args: []const u8, text: []const u8, class: Class) Rule {
    return .{ .name = name, .min = min, .max = max, .args = args, .text = text, .class = class };
}

const second_now = "date_trunc('second', statement_timestamp())";

const rules = [_]Rule{
    // Strings
    rule("LENGTH", 1, 1, "s", "octet_length($1)", .integer),
    rule("OCTET_LENGTH", 1, 1, "s", "octet_length($1)", .integer),
    rule("BIT_LENGTH", 1, 1, "s", "(octet_length($1) * 8)", .integer),
    rule("CHAR_LENGTH", 1, 1, "t", "char_length($1)", .integer),
    rule("CHARACTER_LENGTH", 1, 1, "t", "char_length($1)", .integer),
    rule("UPPER", 1, 1, "t", "upper($1)", .string),
    rule("UCASE", 1, 1, "t", "upper($1)", .string),
    rule("LOWER", 1, 1, "t", "lower($1)", .string),
    rule("LCASE", 1, 1, "t", "lower($1)", .string),
    rule("LEFT", 2, 2, "ti", "(CASE WHEN $2 <= 0 THEN left($1, 0) ELSE left($1, ($2)::int) END)", .string),
    rule("RIGHT", 2, 2, "ti", "(CASE WHEN $2 <= 0 THEN left($1, 0) ELSE right($1, ($2)::int) END)", .string),
    rule("LPAD", 3, 3, "tit", "(CASE WHEN $2 >= 0 THEN lpad($1, ($2)::int, $3) END)", .string),
    rule("RPAD", 3, 3, "tit", "(CASE WHEN $2 >= 0 THEN rpad($1, ($2)::int, $3) END)", .string),
    rule("LTRIM", 1, 1, "t", "ltrim($1)", .string),
    rule("RTRIM", 1, 1, "t", "rtrim($1)", .string),
    rule("REPLACE", 3, 3, "ttt", "replace($1, $2, $3)", .string),
    rule("REVERSE", 1, 1, "t", "reverse($1)", .string),
    rule("REPEAT", 2, 2, "ti", "repeat($1, ($2)::int)", .string),
    rule("SPACE", 1, 1, "i", "repeat(' ', ($1)::int)", .string),
    rule("CONCAT_WS", 2, capacity - 1, "t", "concat_ws($*)", .string),
    rule("SUBSTRING_INDEX", 3, 3, "tti", "mysql_substring_index($1, $2, $3)", .string),
    rule("FIELD", 2, 32, "a", "mysql_field($*)", .integer),
    rule("ELT", 2, 32, "it", "mysql_elt($*)", .string),
    rule("FIND_IN_SET", 2, 2, "tt", "mysql_find_in_set($1, $2)", .integer),
    rule("HEX", 1, 1, "h", "mysql_hex($1)", .string),
    rule("UNHEX", 1, 1, "t", "mysql_unhex($1)", .binary),
    rule("MD5", 1, 1, "s", "md5($1)", .string),
    rule("SHA", 1, 1, "s", "mysql_sha1($1)", .string),
    rule("SHA1", 1, 1, "s", "mysql_sha1($1)", .string),
    rule("SHA2", 2, 2, "si", "mysql_sha2($1, $2)", .string),
    rule("CRC32", 1, 1, "s", "mysql_crc32($1)", .integer),
    rule("ASCII", 1, 1, "s", "mysql_ascii($1)", .integer),
    rule("FORMAT", 2, 2, "Ni", "mysql_format(round($1, greatest(($2)::int, 0))::text, $2)", .string),
    rule("CONV", 3, 3, "tii", "mysql_conv($1, $2, $3)", .string),
    rule("BIN", 1, 1, "t", "mysql_conv($1, 10, 2)", .string),
    rule("OCT", 1, 1, "t", "mysql_conv($1, 10, 8)", .string),
    rule("STRCMP", 2, 2, "cc", "mysql_strcmp($1, $2)", .integer),
    rule("QUOTE", 1, 1, "t", "mysql_quote($1)", .string),
    rule("INSERT", 4, 4, "tiit", "mysql_insert($1, $2, $3, $4)", .string),
    rule("TO_BASE64", 1, 1, "x", "encode($1, 'base64')", .string),
    rule("FROM_BASE64", 1, 1, "t", "decode($1, 'base64')", .binary),
    rule("UUID", 0, 0, "", "(gen_random_uuid())::text", .string),
    rule("UUID_TO_BIN", 1, 1, "t", "decode(replace(($1)::uuid::text, '-', ''), 'hex')", .binary),
    rule("BIN_TO_UUID", 1, 1, "x", "(encode($1, 'hex')::uuid)::text", .string),
    rule("INET_ATON", 1, 1, "t", "mysql_inet_aton($1)", .integer),
    rule("INET_NTOA", 1, 1, "i", "mysql_inet_ntoa($1)", .string),
    rule("BIT_COUNT", 1, 1, "i", "mysql_bit_count($1)", .integer),
    // Numbers
    rule("SIGN", 1, 1, "n", "(sign($1))::int", .integer),
    rule("SQRT", 1, 1, "f", "mysql_sqrt($1)", .float),
    rule("POW", 2, 2, "ff", "power($1, $2)", .float),
    rule("POWER", 2, 2, "ff", "power($1, $2)", .float),
    rule("EXP", 1, 1, "f", "exp($1)", .float),
    rule("LN", 1, 1, "f", "mysql_ln($1)", .float),
    rule("LOG2", 1, 1, "f", "mysql_log2($1)", .float),
    rule("LOG10", 1, 1, "f", "mysql_log10($1)", .float),
    rule("SIN", 1, 1, "f", "sin($1)", .float),
    rule("COS", 1, 1, "f", "cos($1)", .float),
    rule("TAN", 1, 1, "f", "tan($1)", .float),
    rule("COT", 1, 1, "f", "cot($1)", .float),
    rule("ASIN", 1, 1, "f", "(CASE WHEN abs($1) <= 1 THEN asin($1) END)", .float),
    rule("ACOS", 1, 1, "f", "(CASE WHEN abs($1) <= 1 THEN acos($1) END)", .float),
    rule("ATAN2", 2, 2, "ff", "atan2($1, $2)", .float),
    rule("PI", 0, 0, "", "pi()", .float),
    rule("RADIANS", 1, 1, "f", "radians($1)", .float),
    rule("DEGREES", 1, 1, "f", "degrees($1)", .float),
    rule("RAND", 0, 0, "", "random()", .float),
    // Dates and times
    rule("DATEDIFF", 2, 2, "dd", "($1 - $2)", .integer),
    rule("YEAR", 1, 1, "e", "mysql_date_part('YEAR', $1)", .integer),
    rule("QUARTER", 1, 1, "e", "mysql_date_part('QUARTER', $1)", .integer),
    rule("MONTH", 1, 1, "e", "mysql_date_part('MONTH', $1)", .integer),
    rule("WEEK", 1, 1, "e", "mysql_date_part('WEEK', $1)", .integer),
    rule("WEEK", 2, 2, "ei", "mysql_date_part('WEEK', $1, $2)", .integer),
    rule("WEEKOFYEAR", 1, 1, "e", "mysql_date_part('WEEK', $1, 3)", .integer),
    rule("YEARWEEK", 1, 1, "e", "mysql_date_part('YEARWEEK', $1)", .integer),
    rule("YEARWEEK", 2, 2, "ei", "mysql_date_part('YEARWEEK', $1, $2)", .integer),
    rule("DAY", 1, 1, "e", "mysql_date_part('DAY', $1)", .integer),
    rule("DAYOFMONTH", 1, 1, "e", "mysql_date_part('DAY', $1)", .integer),
    rule("DAYOFWEEK", 1, 1, "e", "mysql_date_part('DAYOFWEEK', $1)", .integer),
    rule("WEEKDAY", 1, 1, "e", "mysql_date_part('WEEKDAY', $1)", .integer),
    rule("DAYOFYEAR", 1, 1, "e", "mysql_date_part('DAYOFYEAR', $1)", .integer),
    rule("HOUR", 1, 1, "w", "mysql_date_part('HOUR', $1)", .integer),
    rule("MINUTE", 1, 1, "w", "mysql_date_part('MINUTE', $1)", .integer),
    rule("SECOND", 1, 1, "w", "mysql_date_part('SECOND', $1)", .integer),
    rule("MICROSECOND", 1, 1, "w", "mysql_date_part('MICROSECOND', $1)", .integer),
    rule("TO_DAYS", 1, 1, "e", "mysql_date_part('TO_DAYS', $1)", .integer),
    rule("TO_SECONDS", 1, 1, "e", "mysql_date_part('TO_SECONDS', $1)", .integer),
    rule("TIME_TO_SEC", 1, 1, "w", "mysql_date_part('TIME_TO_SEC', $1)", .integer),
    rule("DAYNAME", 1, 1, "e", "mysql_dayname($1)", .string),
    rule("MONTHNAME", 1, 1, "e", "mysql_monthname($1)", .string),
    rule("LAST_DAY", 1, 1, "e", "mysql_last_day($1)", .date),
    rule("FROM_DAYS", 1, 1, "i", "mysql_from_days($1)", .date),
    rule("MAKEDATE", 2, 2, "ii", "mysql_makedate($1, $2)", .date),
    rule("MAKETIME", 3, 3, "iin", "mysql_maketime($1, $2, $3)", .string),
    rule("SEC_TO_TIME", 1, 1, "n", "mysql_sec_to_time($1)", .string),
    rule("DATE_FORMAT", 2, 2, "et", "mysql_date_format($1, $2)", .string),
    rule("TIME_FORMAT", 2, 2, "wt", "mysql_time_format($1, $2)", .string),
    rule("TIMEDIFF", 2, 2, "ww", "mysql_timediff($1, $2)", .string),
    rule("UNIX_TIMESTAMP", 0, 0, "", "(floor(extract(epoch from statement_timestamp())))::bigint", .integer),
    rule("UNIX_TIMESTAMP", 1, 1, "Z", "(CASE WHEN $1 < TIMESTAMPTZ '1970-01-01 00:00:00+00' THEN 0 ELSE (floor(extract(epoch from $1)))::bigint END)", .integer),
    rule("FROM_UNIXTIME", 1, 1, "f", "(to_timestamp($1))::timestamp", .datetime),
    rule("FROM_UNIXTIME", 2, 2, "ft", "mysql_date_format((to_timestamp($1))::timestamp, $2)", .string),
    rule("CURDATE", 0, 0, "", "(statement_timestamp())::date", .date),
    rule("CURRENT_DATE", 0, 0, "", "(statement_timestamp())::date", .date),
    rule("UTC_DATE", 0, 0, "", "(statement_timestamp() AT TIME ZONE 'UTC')::date", .date),
    // Conditions
    rule("ISNULL", 1, 1, "r", "($1 IS NULL)", .boolean),
    // Locks a session holds by name
    rule("RELEASE_LOCK", 1, 1, "t", "(pg_advisory_unlock(hashtextextended($1, 0)))::int", .integer),
    // JSON
    rule("JSON_QUOTE", 1, 1, "t", "(to_jsonb($1))::text", .string),
    rule("JSON_ARRAY", 0, capacity - 1, "J", "jsonb_build_array($*)", .json),
    rule("JSON_VALID", 1, 1, "t", "($1 IS JSON)", .boolean),
    rule("JSON_LENGTH", 1, 1, "j", "mysql_json_length(($1)::text)", .integer),
    rule("JSON_TYPE", 1, 1, "j", "mysql_json_type(($1)::text)", .string),
    rule("JSON_DEPTH", 1, 1, "j", "mysql_json_depth(($1)::text)", .integer),
    rule("JSON_PRETTY", 1, 1, "j", "jsonb_pretty($1)", .string),
    rule("JSON_CONTAINS", 2, 2, "jj", "($1 @> $2)", .boolean),
    rule("JSON_KEYS", 1, 1, "j", "(CASE WHEN jsonb_typeof($1) = 'object' THEN (SELECT coalesce(jsonb_agg(\"$k\"), '[]'::jsonb) FROM jsonb_object_keys($1) AS \"$j\"(\"$k\")) END)", .json),
    // Aggregates and windows without a rule of their own
    rule("STD", 1, 1, "f", "stddev_pop($1)", .float),
    rule("STDDEV", 1, 1, "f", "stddev_pop($1)", .float),
    rule("STDDEV_POP", 1, 1, "f", "stddev_pop($1)", .float),
    rule("STDDEV_SAMP", 1, 1, "f", "stddev_samp($1)", .float),
    rule("VARIANCE", 1, 1, "f", "var_pop($1)", .float),
    rule("VAR_POP", 1, 1, "f", "var_pop($1)", .float),
    rule("VAR_SAMP", 1, 1, "f", "var_samp($1)", .float),
    rule("BIT_OR", 1, 1, "i", "coalesce(bit_or($1), 0)", .integer),
    rule("BIT_XOR", 1, 1, "i", "coalesce(bit_xor($1), 0)", .integer),
    rule("BIT_AND", 1, 1, "i", "coalesce((bit_and($1))::numeric, 18446744073709551615)", .decimal),
    rule("JSON_ARRAYAGG", 1, 1, "J", "jsonb_agg($1)", .json),
    rule("JSON_OBJECTAGG", 2, 2, "tJ", "jsonb_object_agg($1, $2)", .json),
    rule("ROW_NUMBER", 0, 0, "", "row_number()", .integer),
    rule("RANK", 0, 0, "", "rank()", .integer),
    rule("DENSE_RANK", 0, 0, "", "dense_rank()", .integer),
    rule("PERCENT_RANK", 0, 0, "", "percent_rank()", .float),
    rule("CUME_DIST", 0, 0, "", "cume_dist()", .float),
    rule("NTILE", 1, 1, "i", "ntile(($1)::int)", .integer),
};

/// Functions MySQL 8 has and this dialect refuses by name (the engine
/// would only say that they do not exist).
const refused = [_][]const u8{
    "JSON_SEARCH",  "JSON_MERGE",    "JSON_MERGE_PATCH", "JSON_MERGE_PRESERVE", "JSON_OVERLAPS", "JSON_SCHEMA_VALID", "JSON_ARRAY_INSERT", "SOUNDEX",
    "AES_ENCRYPT",  "AES_DECRYPT",   "COMPRESS",         "UNCOMPRESS",          "UUID_SHORT",    "SLEEP",             "BENCHMARK",         "LOAD_FILE",
    "RANDOM_BYTES", "WEIGHT_STRING", "MATCH",            "EXTRACTVALUE",        "UPDATEXML",     "IS_FREE_LOCK",      "IS_USED_LOCK",      "EXPORT_SET",
    "MAKE_SET",     "ORD",           "INET6_ATON",       "INET6_NTOA",          "REGEXP_INSTR",  "PERIOD_ADD",        "PERIOD_DIFF",       "GET_FORMAT",
};

const aggregates = [_][]const u8{ "STD", "STDDEV", "STDDEV_POP", "STDDEV_SAMP", "VARIANCE", "VAR_POP", "VAR_SAMP", "BIT_OR", "BIT_XOR", "BIT_AND", "JSON_ARRAYAGG", "JSON_OBJECTAGG" };

// ---- arguments ----------------------------------------------------------

/// Reads `( ... )` (the current token is the parenthesis).
fn read(self: *Translator, args: *Arguments) Error!void {
    try self.expectSymbol(.lparen);
    args.count = 0;
    if (self.takeSymbol(.rparen)) return;
    while (true) {
        try readOne(self, args);
        if (!self.takeSymbol(.comma)) break;
    }
    // CHAR(77 USING utf8mb4)
    if (self.takeWord("USING")) self.at += 1;
    try self.expectSymbol(.rparen);
}

fn readOne(self: *Translator, args: *Arguments) Error!void {
    if (args.count == capacity) return self.fail(error.ProgramLimitExceeded, "too many function arguments (maximum {d})", .{capacity});
    args.tokens[args.count] = self.at;
    args.exprs[args.count] = try self.expression();
    args.ends[args.count] = self.len;
    args.count += 1;
    self.call_end = 0;
}

/// Converts argument `index` in place; the ends of the later ones move.
fn convert(self: *Translator, args: *Arguments, index: usize, letter: u8) Error!void {
    const expr = args.exprs[index];
    const start = expr.start;
    const old = args.ends[index];
    const class = expr.ty.class;
    var end = old;
    switch (letter) {
        'r' => end = try self.convertRange(expr, end, .raw),
        'a' => end = if (class == .param) try self.wrap(start, end, "(", ")::text") else if (class == .timestamp) try self.wrap(start, end, "(", ")::timestamp") else try self.convertRange(expr, end, .raw),
        'n' => end = if (class == .param or class == .null_value) try self.wrap(start, end, "(", ")::numeric") else try self.convertRange(expr, end, .number),
        'N' => end = try self.convertRange(expr, end, .numeric),
        'f' => end = try self.convertRange(expr, end, .float),
        'i' => end = try self.convertRange(expr, end, .integer),
        't' => end = try self.convertRange(expr, end, .text),
        's' => end = try self.convertRange(expr, end, .string),
        'c' => end = if (class == .param) try self.wrap(start, end, "lower((", ")::text)") else try self.convertRange(expr, end, .folded),
        'b' => end = try self.convertRange(expr, end, .boolean),
        'd' => end = try self.convertArgument(expr, end, .date),
        'D' => end = try self.convertArgument(expr, end, .datetime),
        // UNIX_TIMESTAMP of what is no date is 0, as of one before 1970.
        'Z' => end = if (expr.literal == .string and !self.stored and dates.parse(try self.stringAt(expr.token)) == null) blk: {
            try self.checkMoment(expr, false);
            break :blk try self.replace(start, end, "TIMESTAMPTZ '-infinity'");
        } else try self.convertRange(expr, end, .timestamp),
        'e', 'w' => {
            try self.checkMoment(expr, letter == 'w');
            end = switch (class) {
                .date, .datetime, .time => end,
                .timestamp => try self.wrap(start, end, "(", ")::timestamp"),
                else => try self.convertRange(expr, end, .text),
            };
        },
        'h' => end = switch (class) {
            .integer, .decimal, .float, .binary => end,
            .boolean => try self.convertRange(expr, end, .number),
            else => try self.convertRange(expr, end, .text),
        },
        'j' => {
            if (class != .json) {
                end = try self.convertRange(expr, end, .text);
                end = try self.wrap(start, end, "(", ")::jsonb");
            }
        },
        'J' => {
            end = try self.convertRange(expr, end, .json);
            end = try self.wrap(start, end, "coalesce(", ", 'null'::jsonb)");
        },
        'x' => end = if (class == .param) try self.wrap(start, end, "(", ")::bytea") else try self.convertRange(expr, end, .binary),
        else => unreachable,
    }
    args.ends[index] = end;
    if (end >= old) {
        for (args.exprs[index + 1 .. args.count], args.ends[index + 1 .. args.count]) |*later, *later_end| {
            later.start += end - old;
            later_end.* += end - old;
        }
    } else for (args.exprs[index + 1 .. args.count], args.ends[index + 1 .. args.count]) |*later, *later_end| {
        later.start -= old - end;
        later_end.* -= old - end;
    }
}

/// Replaces the arguments (everything from `start`) with `template`.
fn build(self: *Translator, start: usize, args: *const Arguments, template: []const u8) Error!void {
    if (self.stored and std.mem.indexOf(u8, template, "mysql_") != null) return self.unsupported("function in a stored expression (default, generated column, CHECK or index)");
    const size = self.len - start;
    if (size > self.temp.len) return self.fail(error.ProgramLimitExceeded, "a function call is too long", .{});
    @memcpy(self.temp[0..size], self.out[start..self.len]);
    self.len = start;
    var at: usize = 0;
    while (std.mem.indexOfScalar(u8, template[at..], '$')) |found| {
        const next = template[at + found + 1];
        if (next == '*') {
            try self.put(template[at .. at + found]);
            for (0..args.count) |index| {
                if (index != 0) try self.put(", ");
                try self.put(self.temp[args.exprs[index].start - start .. args.ends[index] - start]);
            }
        } else if (std.ascii.isDigit(next)) {
            try self.put(template[at .. at + found]);
            const index = next - '1';
            try self.put(self.temp[args.exprs[index].start - start .. args.ends[index] - start]);
        } else try self.put(template[at .. at + found + 2]);
        at += found + 2;
    }
    try self.put(template[at..]);
}

fn result(start: usize, class: Class) Expr {
    return .{ .start = start, .ty = .{ .class = class, .wide = true } };
}

/// A date or time with `scale` fractional digits (-1: not known).
fn moment(start: usize, class: Class, scale: i8) Expr {
    return .{ .start = start, .ty = .{ .class = class, .scale = scale } };
}

/// The collation of a string made from several.
fn collate(args: *const Arguments) model.Collation {
    var out: model.Collation = .weak;
    for (args.exprs[0..args.count]) |*expr| {
        if (expr.ty.collation == .binary) return .binary;
        if (expr.ty.collation == .insensitive) out = .insensitive;
    }
    return out;
}

fn wrongCount(self: *Translator, name: []const u8) Error {
    return self.fail(error.UndefinedFunction, "Incorrect parameter count in the call to native function '{s}'", .{name[0..@min(name.len, 64)]});
}

/// Converts every argument to the type MySQL gives their set.
fn unifyFrom(self: *Translator, args: *Arguments, first: usize) Error!Ty {
    const ty = Translator.commonType(args.exprs[first..args.count]);
    for (first..args.count) |index| {
        const class = args.exprs[index].ty.class;
        if (class == .null_value) continue;
        const letter: u8 = switch (ty.class) {
            .string => 't',
            .integer, .decimal => 'n',
            .float => 'f',
            .datetime => 'D',
            .json => 'j',
            else => 'r',
        };
        if (class == ty.class and class != .boolean) continue;
        try convert(self, args, index, letter);
    }
    return ty;
}

// ---- calls --------------------------------------------------------------

/// `name(...)` at the current token.
pub fn call(self: *Translator) Error!Expr {
    const start = self.len;
    const at = self.at;
    const name = self.text(at);
    if (try special(self, name, start)) |expr| return window(self, expr);
    self.at = at + 1;
    var aggregate = false;
    for (&aggregates) |entry| aggregate = aggregate or eql(entry, name);
    if (aggregate) enterAggregate(self);
    defer if (aggregate) leaveAggregate(self);
    var args: Arguments = .{};
    try read(self, &args);
    var known = false;
    for (&rules) |*entry| {
        if (!eql(entry.name, name)) continue;
        known = true;
        if (args.count < entry.min or args.count > entry.max) continue;
        for (0..args.count) |index| try convert(self, &args, index, entry.args[@min(index, entry.args.len - 1)]);
        try build(self, start, &args, entry.text);
        var out = result(start, entry.class);
        out.ty.scale = if (entry.class == .decimal) 0 else -1;
        if (entry.class == .string) out.ty.collation = collate(&args);
        if (entry.class == .datetime) {
            // FROM_UNIXTIME(n): as many digits as the number has.
            const given = args.exprs[0].ty;
            if (given.class == .integer) out.ty.scale = 0 else if (given.class == .decimal and given.scale >= 0) out.ty.scale = @min(given.scale, 6);
        }
        return window(self, out);
    }
    if (known) return wrongCount(self, name);
    for (&refused) |entry| if (eql(entry, name)) return self.unsupported(entry);
    // A function of the database's own.
    for (0..args.count) |index| try convert(self, &args, index, 'r');
    try build(self, start, &args, "$*");
    var lower: [64]u8 = undefined;
    if (name.len > lower.len) return self.syntax();
    for (name, lower[0..name.len]) |byte, *slot| slot.* = std.ascii.toLower(byte);
    try self.put(")");
    try self.insertAt(start, "\"(");
    try self.insertAt(start, lower[0..name.len]);
    try self.insertAt(start, "\"");
    return .{ .start = start };
}

fn enterAggregate(self: *Translator) void {
    if (self.currentFrame()) |frame| frame.aggregate += 1;
}

fn leaveAggregate(self: *Translator) void {
    if (self.currentFrame()) |frame| frame.aggregate -= 1;
}

/// OVER (...) after a call.
fn window(self: *Translator, expr: Expr) Error!Expr {
    if (!self.isWord("OVER")) return expr;
    // A cast or a coalesce around the aggregate takes the window inside.
    self.at += 1;
    const from = self.len;
    try self.put(" OVER ");
    try self.windowDefinition();
    if (self.call_end != 0 and self.call_end > expr.start and self.call_end < from) {
        // out[call_end..from] is what follows the function itself.
        std.mem.rotate(u8, self.out[self.call_end..self.len], from - self.call_end);
    }
    self.call_end = 0;
    return expr;
}

fn special(self: *Translator, name: []const u8, start: usize) Error!?Expr {
    self.call_end = 0;
    const Which = enum { IF, IFNULL, COALESCE, NULLIF, CONCAT, SUBSTRING, SUBSTR, MID, TRIM, INSTR, LOCATE, POSITION, CHAR, CAST, CONVERT, EXTRACT, DATE, TIME, TIMESTAMP, NOW, CURRENT_TIMESTAMP, LOCALTIME, LOCALTIMESTAMP, SYSDATE, CURTIME, CURRENT_TIME, UTC_TIMESTAMP, UTC_TIME, DATE_ADD, ADDDATE, DATE_SUB, SUBDATE, TIMESTAMPADD, TIMESTAMPDIFF, ADDTIME, SUBTIME, STR_TO_DATE, CONVERT_TZ, COUNT, SUM, AVG, MIN, MAX, GROUP_CONCAT, ANY_VALUE, GROUPING, LAG, LEAD, FIRST_VALUE, LAST_VALUE, NTH_VALUE, ABS, CEIL, CEILING, FLOOR, ROUND, TRUNCATE, MOD, LOG, ATAN, GREATEST, LEAST, LAST_INSERT_ID, FOUND_ROWS, ROW_COUNT, CONNECTION_ID, DATABASE, SCHEMA, USER, CURRENT_USER, SESSION_USER, SYSTEM_USER, VERSION, CHARSET, COLLATION, VALUES, GET_LOCK, REGEXP_LIKE, REGEXP_REPLACE, REGEXP_SUBSTR, JSON_EXTRACT, JSON_UNQUOTE, JSON_VALUE, JSON_OBJECT, JSON_SET, JSON_INSERT, JSON_REPLACE, JSON_REMOVE, JSON_ARRAY_APPEND, JSON_CONTAINS, JSON_CONTAINS_PATH, JSON_LENGTH, JSON_KEYS, INTERVAL };
    var upper: [24]u8 = undefined;
    if (name.len > upper.len) return null;
    for (name, upper[0..name.len]) |byte, *slot| slot.* = std.ascii.toUpper(byte);
    const which = std.meta.stringToEnum(Which, upper[0..name.len]) orelse return null;
    self.at += 1;
    var args: Arguments = .{};
    switch (which) {
        .IF => {
            try read(self, &args);
            if (args.count != 3) return wrongCount(self, name);
            try convert(self, &args, 0, 'b');
            const ty = try unifyFrom(self, &args, 1);
            try build(self, start, &args, "(CASE WHEN $1 THEN $2 ELSE $3 END)");
            return .{ .start = start, .ty = ty };
        },
        .IFNULL, .COALESCE => {
            try read(self, &args);
            if (args.count == 0 or (which == .IFNULL and args.count != 2)) return wrongCount(self, name);
            const ty = try unifyFrom(self, &args, 0);
            try build(self, start, &args, "coalesce($*)");
            return .{ .start = start, .ty = ty };
        },
        .NULLIF => {
            try read(self, &args);
            if (args.count != 2) return wrongCount(self, name);
            const end = self.at;
            _ = try self.compare(args.exprs[0], args.exprs[1], " = ");
            try self.insertAt(start, "(CASE WHEN ");
            try self.put(" THEN NULL ELSE ");
            self.at = args.tokens[0];
            const first = try self.expression();
            try self.convert(first, .raw);
            self.at = end;
            try self.put(" END)");
            var ty = first.ty;
            if (ty.class == .boolean) ty.class = .integer;
            return .{ .start = start, .ty = ty };
        },
        .CONCAT => {
            try read(self, &args);
            if (args.count == 0) return wrongCount(self, name);
            for (0..args.count) |index| try convert(self, &args, index, 't');
            // `||` is NULL when a part is, as CONCAT is.
            var index = args.count;
            while (index > 1) {
                index -= 1;
                try self.insertAt(args.exprs[index].start, " || ");
            }
            try self.insertAt(start, "(");
            try self.put(")");
            return .{ .start = start, .ty = .{ .class = .string, .collation = collate(&args) } };
        },
        .SUBSTRING, .SUBSTR, .MID => {
            try self.expectSymbol(.lparen);
            try readOne(self, &args);
            const words = self.takeWord("FROM");
            if (!words) try self.expectSymbol(.comma);
            try readOne(self, &args);
            if (if (words) self.takeWord("FOR") else self.takeSymbol(.comma)) try readOne(self, &args);
            try self.expectSymbol(.rparen);
            const collation = collate(&args);
            // From a literal position on, both count alike.
            const plain = args.exprs[1].literal == .number and args.exprs[1].ty.class == .integer and !std.mem.eql(u8, self.text(args.exprs[1].token), "0") and (args.count == 2 or args.exprs[2].literal == .number);
            const binary = args.exprs[0].ty.class == .binary;
            try convert(self, &args, 0, if (plain) 's' else 't');
            for (1..args.count) |index| try convert(self, &args, index, 'i');
            try build(self, start, &args, if (plain) (if (args.count == 2) "substring($1, $2)" else "substring($1, $2, $3)") else "mysql_substring($*)");
            return .{ .start = start, .ty = .{ .class = if (plain and binary) .binary else .string, .collation = collation } };
        },
        .TRIM => {
            try self.expectSymbol(.lparen);
            const leading = self.takeWord("LEADING");
            const trailing = !leading and self.takeWord("TRAILING");
            const both = !leading and !trailing and self.takeWord("BOTH");
            var removed = false;
            if (!((leading or trailing or both) and self.isWord("FROM"))) {
                try readOne(self, &args);
                removed = self.isWord("FROM");
            }
            if (self.takeWord("FROM")) try readOne(self, &args);
            try self.expectSymbol(.rparen);
            const collation = collate(&args);
            for (0..args.count) |index| try convert(self, &args, index, 't');
            const template: []const u8 = if (removed) (if (leading) "mysql_trim('L', $1, $2)" else if (trailing) "mysql_trim('T', $1, $2)" else "mysql_trim('B', $1, $2)") else (if (leading) "ltrim($1)" else if (trailing) "rtrim($1)" else "btrim($1)");
            try build(self, start, &args, template);
            return .{ .start = start, .ty = .{ .class = .string, .collation = collation } };
        },
        .INSTR, .LOCATE, .POSITION => {
            try self.expectSymbol(.lparen);
            if (which == .POSITION) {
                // POSITION(needle IN text): IN ends the first operand.
                args.tokens[0] = self.at;
                args.exprs[0] = try self.bitOr();
                args.ends[0] = self.len;
                args.count = 1;
                try self.expectWord("IN");
                try readOne(self, &args);
            } else {
                try readOne(self, &args);
                try self.expectSymbol(.comma);
                try readOne(self, &args);
                if (which == .LOCATE and self.takeSymbol(.comma)) try readOne(self, &args);
            }
            try self.expectSymbol(.rparen);
            const letter: u8 = if (args.exprs[0].ty.collation == .binary or args.exprs[1].ty.collation == .binary) 't' else 'c';
            try convert(self, &args, 0, letter);
            try convert(self, &args, 1, letter);
            if (args.count == 3) try convert(self, &args, 2, 'i');
            try build(self, start, &args, if (args.count == 3) "mysql_locate($1, $2, $3)" else if (which == .INSTR) "strpos($1, $2)" else "strpos($2, $1)");
            return result(start, .integer);
        },
        .CHAR => {
            try read(self, &args);
            for (0..args.count) |index| try convert(self, &args, index, 'i');
            try build(self, start, &args, "mysql_char($*)");
            return result(start, .string);
        },
        .CAST, .CONVERT => {
            try self.expectSymbol(.lparen);
            const value = try self.expression();
            if (which == .CAST) try self.expectWord("AS") else if (self.takeWord("USING")) {
                var charset: Translator.Name = .{};
                try self.takeName(&charset);
                try self.expectSymbol(.rparen);
                if (eql(charset.slice(), "binary")) {
                    try self.convert(value, .binary);
                    return result(start, .binary);
                }
                try self.convert(value, .text);
                return .{ .start = start, .ty = .{ .class = .string, .collation = value.ty.collation } };
            } else try self.expectSymbol(.comma);
            const out = try castTo(self, value);
            try self.expectSymbol(.rparen);
            return out;
        },
        .EXTRACT => {
            try self.expectSymbol(.lparen);
            const unit = try unitName(self);
            try self.expectWord("FROM");
            try readOne(self, &args);
            try self.expectSymbol(.rparen);
            const hours = std.mem.startsWith(u8, unit, "HOUR") or std.mem.startsWith(u8, unit, "MINUTE") or std.mem.endsWith(u8, unit, "SECOND");
            try convert(self, &args, 0, if (hours) 'w' else 'e');
            try build(self, start, &args, "mysql_date_part('?', $1)");
            const mark = std.mem.indexOfScalar(u8, self.out[start..self.len], '?').?;
            _ = try self.replace(start + mark, start + mark + 1, unit);
            return result(start, .integer);
        },
        .DATE => {
            try read(self, &args);
            if (args.count != 1) return wrongCount(self, name);
            try convert(self, &args, 0, 'd');
            return result(start, .date);
        },
        .TIME => {
            try read(self, &args);
            if (args.count != 1) return wrongCount(self, name);
            _ = try self.convertArgument(args.exprs[0], self.len, .time);
            return moment(start, .time, Translator.secondsScale(args.exprs[0].ty));
        },
        .TIMESTAMP => {
            try read(self, &args);
            if (args.count == 0 or args.count > 2) return wrongCount(self, name);
            try convert(self, &args, 0, 'D');
            if (args.count == 2) {
                try convert(self, &args, 1, if (self.stored) 't' else 'w');
                try build(self, start, &args, if (self.stored) "($1 + ($2)::interval)" else "($1 + (mysql_time_text(($2)::text))::interval)");
                return moment(start, .datetime, -1);
            }
            return moment(start, .datetime, Translator.secondsScale(args.exprs[0].ty));
        },
        .NOW, .CURRENT_TIMESTAMP, .LOCALTIME, .LOCALTIMESTAMP, .SYSDATE, .CURTIME, .CURRENT_TIME, .UTC_TIMESTAMP, .UTC_TIME => {
            try self.expectSymbol(.lparen);
            var digits: u8 = 0;
            if (self.token().kind == .number) {
                digits = std.fmt.parseInt(u8, self.text(self.at), 10) catch 7;
                self.at += 1;
                if (digits > 6) return self.fail(error.InvalidParameterValue, "Too-big precision specified for '{s}'. Maximum is 6", .{name});
            }
            try self.expectSymbol(.rparen);
            return try clock(self, start, switch (which) {
                .SYSDATE => .wall,
                .CURTIME, .CURRENT_TIME => .time,
                .UTC_TIMESTAMP => .utc,
                .UTC_TIME => .utc_time,
                else => .now,
            }, digits);
        },
        .DATE_ADD, .ADDDATE, .DATE_SUB, .SUBDATE => {
            const outer = self.at - 1;
            try self.expectSymbol(.lparen);
            const first = self.at;
            const left = try self.expression();
            try self.expectSymbol(.comma);
            const plus = which == .DATE_ADD or which == .ADDDATE;
            if (self.takeWord("INTERVAL")) {
                const out = try self.addInterval(left, plus);
                try self.expectSymbol(.rparen);
                if (self.moved.first != 0) self.moved = .{ .outer = outer, .first = first, .last = self.at, .call = true };
                return out;
            }
            if (which == .DATE_ADD or which == .DATE_SUB) return self.syntax();
            // ADDDATE(date, days)
            args.exprs[0] = left;
            args.ends[0] = self.len;
            args.count = 1;
            try readOne(self, &args);
            try self.expectSymbol(.rparen);
            const day = try self.dateOnly(left);
            try convert(self, &args, 0, if (day) 'd' else 'D');
            try convert(self, &args, 1, 'i');
            try build(self, start, &args, if (day) (if (plus) "($1 + ($2)::int)" else "($1 - ($2)::int)") else (if (plus) "($1 + ($2)::float8 * INTERVAL '1 day')" else "($1 - ($2)::float8 * INTERVAL '1 day')"));
            var out = moment(start, if (day) .date else .datetime, Translator.secondsScale(left.ty));
            out.ty.shown_text = Translator.movedText(left.ty);
            self.moved = if (left.ty.class == .string and left.literal != .string) .{ .outer = outer, .first = first, .last = self.at, .call = true } else .{};
            return out;
        },
        .TIMESTAMPADD => {
            const outer = self.at - 1;
            try self.expectSymbol(.lparen);
            const unit = try unitName(self);
            const quarter = std.mem.eql(u8, unit, "QUARTER");
            try self.expectSymbol(.comma);
            try readOne(self, &args);
            try self.expectSymbol(.comma);
            try readOne(self, &args);
            try self.expectSymbol(.rparen);
            const dated = try self.dateOnly(args.exprs[1]);
            const day = dated and (std.mem.eql(u8, unit, "DAY") or std.mem.eql(u8, unit, "WEEK") or std.mem.eql(u8, unit, "MONTH") or quarter or std.mem.eql(u8, unit, "YEAR"));
            try convert(self, &args, 0, 'f');
            try convert(self, &args, 1, if (day) 'd' else 'D');
            try build(self, start, &args, if (day) "(($2 + $1 * INTERVAL '? #'))::date" else "($2 + $1 * INTERVAL '? #')");
            const mark = start + std.mem.lastIndexOfScalar(u8, self.out[start..self.len], '?').?;
            _ = try self.replace(mark + 2, mark + 3, if (quarter) "MONTH" else unit);
            _ = try self.replace(mark, mark + 1, if (quarter) "3" else "1");
            const step: i8 = if (std.mem.eql(u8, unit, "MICROSECOND")) 6 else if (args.exprs[0].ty.class == .integer) 0 else -1;
            var out = moment(start, if (day) .date else .datetime, Translator.widerScale(if (dated) 0 else Translator.secondsScale(args.exprs[1].ty), step));
            out.ty.shown_text = Translator.movedText(args.exprs[1].ty);
            const whole_days = for ([_][]const u8{ "DAY", "WEEK", "MONTH", "QUARTER", "YEAR" }) |known| {
                if (std.mem.eql(u8, unit, known)) break true;
            } else false;
            self.moved = if (whole_days and args.exprs[1].ty.class == .string and args.exprs[1].literal != .string)
                .{ .outer = outer, .first = args.tokens[1], .last = self.at, .call = true }
            else
                .{};
            return out;
        },
        .TIMESTAMPDIFF => {
            try self.expectSymbol(.lparen);
            const unit = try unitName(self);
            try self.expectSymbol(.comma);
            try readOne(self, &args);
            try self.expectSymbol(.comma);
            try readOne(self, &args);
            try self.expectSymbol(.rparen);
            try convert(self, &args, 0, 'e');
            try convert(self, &args, 1, 'e');
            try build(self, start, &args, "mysql_difference('?', $1, $2)");
            const mark = start + std.mem.indexOfScalar(u8, self.out[start..self.len], '?').?;
            _ = try self.replace(mark, mark + 1, unit);
            return result(start, .integer);
        },
        .ADDTIME, .SUBTIME => {
            try read(self, &args);
            if (args.count != 2) return wrongCount(self, name);
            const instant = args.exprs[0].ty.class.temporal();
            try convert(self, &args, 0, if (instant) 'D' else 'w');
            try convert(self, &args, 1, if (self.stored) 't' else 'w');
            const add = which == .ADDTIME;
            const template: []const u8 = if (!instant) (if (add) "mysql_time_add($1, $2, 1)" else "mysql_time_add($1, $2, -1)") else if (self.stored) (if (add) "($1 + ($2)::interval)" else "($1 - ($2)::interval)") else (if (add) "($1 + (mysql_time_text(($2)::text))::interval)" else "($1 - (mysql_time_text(($2)::text))::interval)");
            try build(self, start, &args, template);
            return if (instant) moment(start, .datetime, -1) else result(start, .string);
        },
        .STR_TO_DATE => {
            try read(self, &args);
            if (args.count != 2) return wrongCount(self, name);
            var class: Class = .datetime;
            var scale: i8 = -1;
            if (args.exprs[1].literal == .string) {
                const pattern = try self.stringAt(args.exprs[1].token);
                scale = if (std.mem.indexOf(u8, pattern, "%f") != null) 6 else 0;
                if (!dates.patternHasTime(pattern)) class = .date else if (!dates.patternHasDate(pattern)) class = .time;
            }
            try convert(self, &args, 0, 't');
            try convert(self, &args, 1, 't');
            try build(self, start, &args, switch (class) {
                .date => "mysql_str_to_date_only($1, $2)",
                .time => "mysql_str_to_time($1, $2)",
                else => "mysql_str_to_date($1, $2)",
            });
            return moment(start, class, scale);
        },
        .CONVERT_TZ => {
            try read(self, &args);
            if (args.count != 3) return wrongCount(self, name);
            if (args.exprs[1].literal != .string or args.exprs[2].literal != .string) return self.unsupported("CONVERT_TZ with a time zone that is not a literal");
            var zones: [2]Zone = undefined;
            for (&zones, 1..) |*zone, index| try zone.read(self, args.exprs[index].token);
            self.len = args.ends[0];
            args.count = 1;
            const scale = Translator.secondsScale(args.exprs[0].ty);
            try convert(self, &args, 0, 'D');
            if (zones[0].offset) |minutes| {
                try self.print(" - INTERVAL '{d} minutes') AT TIME ZONE 'UTC')", .{minutes});
                try self.insertAt(start, "((");
            } else {
                try self.put(" AT TIME ZONE ");
                try self.putString(zones[0].name[0..zones[0].len]);
                try self.put(")");
                try self.insertAt(start, "(");
            }
            if (zones[1].offset) |minutes| {
                try self.print(" AT TIME ZONE 'UTC') + INTERVAL '{d} minutes')", .{minutes});
                try self.insertAt(start, "((");
            } else {
                try self.put(" AT TIME ZONE ");
                try self.putString(zones[1].name[0..zones[1].len]);
                try self.put(")");
                try self.insertAt(start, "(");
            }
            return moment(start, .datetime, scale);
        },
        .COUNT => {
            enterAggregate(self);
            defer leaveAggregate(self);
            try self.expectSymbol(.lparen);
            if (self.takeSymbol(.star)) {
                try self.expectSymbol(.rparen);
                try self.put("count(*)");
                return result(start, .integer);
            }
            const distinct = self.takeWord("DISTINCT");
            while (true) {
                try readOne(self, &args);
                if (!self.takeSymbol(.comma)) break;
            }
            try self.expectSymbol(.rparen);
            for (0..args.count) |index| {
                const ty = args.exprs[index].ty;
                try convert(self, &args, index, if (distinct and ty.class == .string and ty.collation == .insensitive) 'c' else if (ty.class == .param) 't' else 'r');
            }
            if (args.count == 1) {
                try build(self, start, &args, if (distinct) "count(DISTINCT $1)" else "count($1)");
                return result(start, .integer);
            }
            if (!distinct) return self.syntax();
            // A row with a NULL is not counted.
            try build(self, start, &args, "count(DISTINCT ($*)) FILTER (WHERE num_nulls($*) = 0)");
            return result(start, .integer);
        },
        .SUM, .AVG => {
            enterAggregate(self);
            defer leaveAggregate(self);
            try self.expectSymbol(.lparen);
            const distinct = self.takeWord("DISTINCT");
            try readOne(self, &args);
            try self.expectSymbol(.rparen);
            var ty = args.exprs[0].ty;
            if (ty.class == .boolean) ty = .{ .class = .integer };
            try convert(self, &args, 0, 'n');
            const exact = ty.class == .integer or ty.class == .decimal;
            const scale: i8 = if (ty.class == .integer) 0 else if (ty.class == .decimal) ty.scale else -1;
            const sum = which == .SUM;
            try build(self, start, &args, if (sum) (if (distinct) "sum(DISTINCT $1)" else "sum($1)") else (if (distinct) "avg(DISTINCT $1)" else "avg($1)"));
            if (exact and scale >= 0 and !sum) {
                const places = @min(scale +| 4, 30);
                self.call_end = self.len;
                try self.print(", {d})", .{places});
                try self.insertAt(start, "round(");
                self.call_end += "round(".len;
                return .{ .start = start, .ty = .{ .class = .decimal, .scale = places } };
            }
            if (sum and ty.class == .integer) {
                self.call_end = self.len;
                try self.put("::numeric");
            }
            return .{ .start = start, .ty = .{ .class = if (exact) .decimal else .float, .scale = scale } };
        },
        .MIN, .MAX => {
            enterAggregate(self);
            defer leaveAggregate(self);
            try self.expectSymbol(.lparen);
            _ = self.takeWord("DISTINCT");
            try readOne(self, &args);
            try self.expectSymbol(.rparen);
            const ty = args.exprs[0].ty;
            const text = ty.class.textual() and ty.collation != .binary;
            if (text) {
                // The value MySQL's collation puts first, as it is stored.
                if (self.isWord("OVER")) return self.unsupported("MIN or MAX of case-insensitive strings as a window function");
                try convert(self, &args, 0, 't');
                try build(self, start, &args, if (which == .MIN) "(array_agg($1 ORDER BY lower($1), $1) FILTER (WHERE $1 IS NOT NULL))[1]" else "(array_agg($1 ORDER BY lower($1) DESC, $1) FILTER (WHERE $1 IS NOT NULL))[1]");
                return .{ .start = start, .ty = .{ .class = .string, .collation = ty.collation } };
            }
            try convert(self, &args, 0, if (ty.class == .param) 't' else if (ty.class == .json) 't' else 'r');
            try build(self, start, &args, if (which == .MIN) "min($1)" else "max($1)");
            return .{ .start = start, .ty = if (ty.class == .boolean) .{ .class = .integer } else ty };
        },
        .GROUP_CONCAT => return try groupConcat(self, start),
        .ANY_VALUE => {
            enterAggregate(self);
            defer leaveAggregate(self);
            try read(self, &args);
            if (args.count != 1) return wrongCount(self, name);
            const ty = args.exprs[0].ty;
            try convert(self, &args, 0, 'r');
            try build(self, start, &args, "any_value($1)");
            return .{ .start = start, .ty = ty };
        },
        .GROUPING => {
            enterAggregate(self);
            defer leaveAggregate(self);
            try read(self, &args);
            for (0..args.count) |index| {
                const ty = args.exprs[index].ty;
                try convert(self, &args, index, if (ty.class == .string and ty.collation == .insensitive) 'c' else 'r');
            }
            try build(self, start, &args, "grouping($*)");
            return result(start, .integer);
        },
        .LAG, .LEAD, .FIRST_VALUE, .LAST_VALUE, .NTH_VALUE => {
            try read(self, &args);
            if (args.count == 0 or args.count > 3) return wrongCount(self, name);
            var ty = args.exprs[0].ty;
            if (args.count == 3) {
                const pair = [_]Expr{ args.exprs[0], args.exprs[2] };
                ty = Translator.commonType(&pair);
            }
            try convert(self, &args, 0, 'r');
            if (args.count > 1) {
                try convert(self, &args, 1, 'i');
                _ = try self.wrap(args.exprs[1].start, args.ends[1], "(", ")::int");
                const grown = "(".len + ")::int".len;
                args.ends[1] += grown;
                if (args.count == 3) {
                    args.exprs[2].start += grown;
                    args.ends[2] += grown;
                    try convert(self, &args, 2, 'r');
                }
            }
            try build(self, start, &args, switch (which) {
                .LAG => "lag($*)",
                .LEAD => "lead($*)",
                .FIRST_VALUE => "first_value($*)",
                .LAST_VALUE => "last_value($*)",
                else => "nth_value($*)",
            });
            if (self.takeWords("RESPECT", "NULLS")) {} else if (self.isWord("IGNORE")) return self.unsupported("IGNORE NULLS");
            if (!self.isWord("OVER")) return self.syntax();
            return .{ .start = start, .ty = ty };
        },
        .ABS, .CEIL, .CEILING, .FLOOR => {
            try read(self, &args);
            if (args.count != 1) return wrongCount(self, name);
            const ty = args.exprs[0].ty;
            try convert(self, &args, 0, 'n');
            const integer = ty.class == .integer or ty.class == .boolean;
            if (integer and which != .ABS) return result(start, .integer);
            try build(self, start, &args, if (which == .ABS) "abs($1)" else if (which == .FLOOR) "floor($1)" else "ceil($1)");
            if (integer) return result(start, .integer);
            const float = ty.class != .decimal and ty.class != .param;
            return .{ .start = start, .ty = .{ .class = if (float) .float else .decimal, .scale = if (which == .ABS) ty.scale else 0 } };
        },
        .ROUND, .TRUNCATE => {
            try read(self, &args);
            const cut = which == .TRUNCATE;
            if (args.count == 0 or args.count > 2 or (cut and args.count != 2)) return wrongCount(self, name);
            const ty = args.exprs[0].ty;
            const integer = ty.class == .integer or ty.class == .boolean;
            var places: ?i8 = if (args.count == 1) 0 else null;
            if (args.count == 2 and args.exprs[1].literal == .number) places = std.fmt.parseInt(i8, self.text(args.exprs[1].token), 10) catch null;
            if (integer and places != null) {
                self.len = args.ends[0];
                try self.convert(args.exprs[0], .number);
                return result(start, .integer);
            }
            const float = !integer and ty.class != .decimal and ty.class != .param;
            if (float and args.count == 1) {
                try convert(self, &args, 0, 'f');
                try build(self, start, &args, "round($1)");
                return result(start, .float);
            }
            try convert(self, &args, 0, 'N');
            if (args.count == 2) try convert(self, &args, 1, 'i');
            try build(self, start, &args, if (args.count == 1) "round($1)" else if (cut) "trunc($1, ($2)::int)" else "round($1, ($2)::int)");
            if (float) {
                try self.put("::float8");
                return result(start, .float);
            }
            var scale: i8 = if (places) |count| @min(@max(count, 0), 30) else -1;
            // More places than the number has leave it as it is.
            if (ty.class == .decimal and ty.scale >= 0 and scale > ty.scale) {
                scale = ty.scale;
                try self.insertAt(start, "round(");
                try self.print(", {d})", .{scale});
            }
            return .{ .start = start, .ty = .{ .class = .decimal, .scale = scale } };
        },
        .MOD => {
            try self.expectSymbol(.lparen);
            const left = try self.expression();
            try self.expectSymbol(.comma);
            const right = try self.expression();
            try self.expectSymbol(.rparen);
            return try self.modulo(left, right);
        },
        .LOG, .ATAN => {
            try read(self, &args);
            if (args.count == 0 or args.count > 2) return wrongCount(self, name);
            for (0..args.count) |index| try convert(self, &args, index, 'f');
            try build(self, start, &args, if (which == .LOG) (if (args.count == 1) "mysql_ln($1)" else "(mysql_ln($2) / nullif(mysql_ln($1), 0))") else if (args.count == 1) "atan($1)" else "atan2($1, $2)");
            return result(start, .float);
        },
        .INTERVAL => {
            // How many of the (ascending) later numbers the first reaches.
            try read(self, &args);
            if (args.count < 2) return wrongCount(self, name);
            for (0..args.count) |index| try convert(self, &args, index, 'n');
            const size = self.len - start;
            if (size > self.temp.len) return self.fail(error.ProgramLimitExceeded, "a function call is too long", .{});
            @memcpy(self.temp[0..size], self.out[start..self.len]);
            self.len = start;
            const first = self.temp[args.exprs[0].start - start .. args.ends[0] - start];
            try self.put("(CASE WHEN ");
            try self.put(first);
            try self.put(" IS NULL THEN -1 ELSE 0");
            for (1..args.count) |index| {
                try self.put(" + CASE WHEN ");
                try self.put(first);
                try self.put(" >= ");
                try self.put(self.temp[args.exprs[index].start - start .. args.ends[index] - start]);
                try self.put(" THEN 1 ELSE 0 END");
            }
            try self.put(" END)");
            return result(start, .integer);
        },
        .GREATEST, .LEAST => {
            try read(self, &args);
            if (args.count < 2) return wrongCount(self, name);
            const ty = try unifyFrom(self, &args, 0);
            // One NULL makes the result NULL.
            try build(self, start, &args, if (which == .GREATEST) "(CASE WHEN num_nulls($*) = 0 THEN greatest($*) END)" else "(CASE WHEN num_nulls($*) = 0 THEN least($*) END)");
            return .{ .start = start, .ty = ty };
        },
        .LAST_INSERT_ID => {
            try read(self, &args);
            if (args.count == 0) {
                try self.print("{d}", .{self.session.last_insert_id});
                return result(start, if (self.session.last_insert_id > std.math.maxInt(i64)) .decimal else .integer);
            }
            try convert(self, &args, 0, 'i');
            try build(self, start, &args, "mysql_set_insert_id($1)");
            return result(start, .integer);
        },
        .FOUND_ROWS, .ROW_COUNT, .CONNECTION_ID => {
            try read(self, &args);
            const number: i64 = if (which == .FOUND_ROWS) self.session.found_rows else if (which == .ROW_COUNT) self.session.row_count else @intCast(self.connection_id);
            try self.print("({d})::bigint", .{number});
            return result(start, .integer);
        },
        .DATABASE, .SCHEMA => {
            try read(self, &args);
            if (self.session.database_len == 0) try self.put("NULL::text") else try self.putString(self.session.databaseName());
            return result(start, .string);
        },
        .USER, .CURRENT_USER, .SESSION_USER, .SYSTEM_USER => {
            try read(self, &args);
            return try account(self, start);
        },
        .VERSION => {
            try read(self, &args);
            try self.putString(session_module.version);
            return result(start, .string);
        },
        .CHARSET, .COLLATION => {
            try read(self, &args);
            if (args.count != 1) return wrongCount(self, name);
            const ty = args.exprs[0].ty;
            self.len = start;
            const binary = !ty.class.textual() and ty.class != .json;
            try self.putString(if (binary) "binary" else if (which == .CHARSET) "utf8mb4" else if (ty.collation == .binary) "utf8mb4_bin" else "utf8mb4_0900_ai_ci");
            return result(start, .string);
        },
        .VALUES => {
            if (!self.upsert) return self.syntax();
            try self.expectSymbol(.lparen);
            var column: Translator.Name = .{};
            try self.takeName(&column);
            while (self.takeSymbol(.dot)) try self.takeName(&column);
            try self.expectSymbol(.rparen);
            return try self.excludedColumn(column.slice());
        },
        .GET_LOCK => {
            try read(self, &args);
            if (args.count != 2) return wrongCount(self, name);
            const no_wait = args.exprs[1].literal == .number and std.mem.eql(u8, self.text(args.exprs[1].token), "0");
            if (!no_wait) return self.unsupported("GET_LOCK with a wait (use a timeout of 0)");
            try convert(self, &args, 0, 't');
            try build(self, start, &args, "(pg_try_advisory_lock(hashtextextended($1, 0)))::int");
            return result(start, .integer);
        },
        .REGEXP_LIKE, .REGEXP_REPLACE, .REGEXP_SUBSTR => {
            try read(self, &args);
            const wanted: usize = if (which == .REGEXP_REPLACE) 3 else 2;
            var sensitive = args.count != 0 and args.exprs[0].ty.collation == .binary;
            if (args.count == wanted + 1 and which == .REGEXP_LIKE) {
                if (args.exprs[2].literal != .string) return self.unsupported("REGEXP match type that is not a literal");
                for (try self.stringAt(args.exprs[2].token)) |byte| switch (byte) {
                    'c' => sensitive = true,
                    'i' => sensitive = false,
                    else => return self.unsupported("REGEXP match type other than 'c' and 'i'"),
                };
            } else if (args.count > wanted) return self.unsupported("REGEXP function with a position or occurrence");
            if (args.count < wanted) return wrongCount(self, name);
            if (which == .REGEXP_REPLACE) {
                if (args.exprs[2].literal != .string or std.mem.indexOfAny(u8, try self.stringAt(args.exprs[2].token), "$\\") != null) return self.unsupported("REGEXP_REPLACE replacement that is not plain text");
            }
            for (0..args.count) |index| try convert(self, &args, index, 't');
            try build(self, start, &args, switch (which) {
                .REGEXP_LIKE => if (sensitive) "($1 ~ $2)" else "($1 ~* $2)",
                .REGEXP_REPLACE => if (sensitive) "regexp_replace($1, $2, $3, 'g')" else "regexp_replace($1, $2, $3, 'gi')",
                else => if (sensitive) "regexp_substr($1, $2)" else "regexp_substr($1, $2, 1, 1, 'i')",
            });
            return result(start, if (which == .REGEXP_LIKE) .boolean else .string);
        },
        .JSON_EXTRACT => {
            try self.expectSymbol(.lparen);
            const document = try self.expression();
            try self.expectSymbol(.comma);
            const path = self.at;
            if (self.token().kind != .string or !self.symbolAt(self.at + 1, .rparen)) {
                const pattern = try self.expression();
                if (!self.isSymbol(.rparen)) return self.unsupported("JSON_EXTRACT with several paths");
                self.at += 1;
                try self.convert(pattern, .text);
                _ = try self.wrap(pattern.start, self.len, "(mysql_json_path(", "))::jsonpath, '{}', true)");
                try self.insertAt(pattern.start, ", ");
                const end = pattern.start;
                if (document.ty.class != .json) _ = try self.wrap(start, try self.convertRange(document, end, .text), "(", ")::jsonb");
                try self.insertAt(start, "jsonb_path_query_first(");
                return result(start, .json);
            }
            self.at += 2;
            return try extractPath(self, document, path, false);
        },
        .JSON_UNQUOTE => {
            try read(self, &args);
            if (args.count != 1) return wrongCount(self, name);
            if (args.exprs[0].ty.class == .json) {
                try build(self, start, &args, "coalesce($1 #>> '{}', ($1)::text)");
            } else {
                try convert(self, &args, 0, 't');
                try build(self, start, &args, "mysql_json_unquote($1)");
            }
            return result(start, .string);
        },
        .JSON_VALUE => {
            try self.expectSymbol(.lparen);
            const document = try self.expression();
            try self.expectSymbol(.comma);
            const path = self.at;
            if (self.token().kind != .string) return self.unsupported("JSON_VALUE path that is not a literal");
            self.at += 1;
            if (self.isWord("RETURNING")) return self.unsupported("JSON_VALUE RETURNING");
            try self.expectSymbol(.rparen);
            _ = try extractPath(self, document, path, false);
            try self.insertAt(start, "(");
            try self.put(" #>> '{}')");
            return result(start, .string);
        },
        .JSON_OBJECT => {
            try read(self, &args);
            if (args.count % 2 != 0) return wrongCount(self, name);
            for (0..args.count) |index| try convert(self, &args, index, if (index % 2 == 0) 't' else 'J');
            try build(self, start, &args, "jsonb_build_object($*)");
            return result(start, .json);
        },
        .JSON_SET, .JSON_INSERT, .JSON_REPLACE, .JSON_REMOVE, .JSON_ARRAY_APPEND, .JSON_CONTAINS, .JSON_CONTAINS_PATH, .JSON_LENGTH, .JSON_KEYS => return try jsonCall(self, start, which == .JSON_SET, which == .JSON_INSERT, name),
    }
}

fn account(self: *Translator, start: usize) Error!Expr {
    var buffer: [80]u8 = undefined;
    const user = self.user[0..@min(self.user.len, 64)];
    @memcpy(buffer[0..user.len], user);
    @memcpy(buffer[user.len..][0..2], "@%");
    try self.putString(buffer[0 .. user.len + 2]);
    return result(start, .string);
}

pub const Clock = enum { now, wall, time, utc, utc_time };

pub fn clock(self: *Translator, start: usize, which: Clock, digits: u8) Error!Expr {
    const source: []const u8 = if (which == .wall) "clock_timestamp()" else "statement_timestamp()";
    // Without a precision the fraction is cut, not rounded.
    var part_buffer: [24]u8 = undefined;
    if (digits == 0) try self.print("date_trunc('second', {s})", .{source}) else if (digits == 3) try self.print("date_trunc('milliseconds', {s})", .{source}) else if (digits == 6) try self.put(source) else {
        const scale = std.math.powi(u32, 10, 6 - digits) catch unreachable;
        const part = std.fmt.bufPrint(&part_buffer, "{d}", .{scale}) catch unreachable;
        try self.print("({s} - mod(extract(microseconds from {s})::int, {s}) * INTERVAL '1 microsecond')", .{ source, source, part });
    }
    if (which == .utc or which == .utc_time) {
        try self.insertAt(start, "(");
        try self.put(" AT TIME ZONE 'UTC')");
    }
    if (which == .time or which == .utc_time) {
        _ = try self.wrap(start, self.len, "(", ")::time");
        try precisionOf(self, digits);
        return moment(start, .time, @intCast(digits));
    }
    if (which != .utc) {
        _ = try self.wrap(start, self.len, "(", ")::timestamp");
        try precisionOf(self, digits);
    }
    return moment(start, .datetime, @intCast(digits));
}

/// The type's `(n)` after a clock's cast, so the client is shown n digits.
/// (A default's text is read back by SHOW CREATE TABLE without it.)
fn precisionOf(self: *Translator, digits: u8) Error!void {
    if (digits != 0 and digits < 6 and !self.stored) try self.print("({d})", .{digits});
}

/// Words that are calls without parentheses.
pub fn bareWord(self: *Translator) Error!?Expr {
    const start = self.len;
    const name = self.text(self.at);
    const Bare = enum { CURRENT_TIMESTAMP, LOCALTIME, LOCALTIMESTAMP, CURRENT_DATE, CURRENT_TIME, UTC_DATE, UTC_TIME, UTC_TIMESTAMP, CURRENT_USER };
    var upper: [24]u8 = undefined;
    if (name.len > upper.len) return null;
    for (name, upper[0..name.len]) |byte, *slot| slot.* = std.ascii.toUpper(byte);
    const which = std.meta.stringToEnum(Bare, upper[0..name.len]) orelse return null;
    self.at += 1;
    switch (which) {
        .CURRENT_TIMESTAMP, .LOCALTIME, .LOCALTIMESTAMP => return try clock(self, start, .now, 0),
        .CURRENT_TIME => return try clock(self, start, .time, 0),
        .UTC_TIME => return try clock(self, start, .utc_time, 0),
        .UTC_TIMESTAMP => return try clock(self, start, .utc, 0),
        .CURRENT_DATE => try self.put("(statement_timestamp())::date"),
        .UTC_DATE => try self.put("(statement_timestamp() AT TIME ZONE 'UTC')::date"),
        .CURRENT_USER => return try account(self, start),
    }
    return result(start, .date);
}

/// A date unit's canonical name (SQL_TSI_ prefixes dropped).
fn unitName(self: *Translator) Error![]const u8 {
    if (self.token().kind != .word) return self.syntax();
    var name = self.text(self.at);
    if (name.len > 8 and eql(name[0..8], "SQL_TSI_")) name = name[8..];
    const names = [_][]const u8{ "MICROSECOND", "SECOND", "MINUTE", "HOUR", "DAY", "WEEK", "MONTH", "QUARTER", "YEAR", "YEAR_MONTH", "DAY_HOUR", "DAY_MINUTE", "DAY_SECOND", "HOUR_MINUTE", "HOUR_SECOND", "MINUTE_SECOND" };
    for (&names) |known| {
        if (!eql(known, name)) continue;
        self.at += 1;
        return known;
    }
    return self.syntax();
}

const Zone = struct {
    offset: ?i64 = null,
    name: [64]u8 = undefined,
    len: usize = 0,

    fn read(self: *Zone, translator: *Translator, token: usize) Error!void {
        self.* = .{};
        const text = try translator.stringAt(token);
        if (zoneOffset(text)) |minutes| {
            self.offset = minutes;
            return;
        }
        const name = if (eql(text, "SYSTEM")) "UTC" else text;
        if (name.len > self.name.len) return translator.fail(error.InvalidParameterValue, "Unknown or incorrect time zone", .{});
        @memcpy(self.name[0..name.len], name);
        self.len = name.len;
    }
};

/// Minutes east of UTC of `+hh:mm`.
pub fn zoneOffset(text: []const u8) ?i64 {
    if (text.len < 5 or text.len > 6 or (text[0] != '+' and text[0] != '-')) return null;
    const colon = std.mem.indexOfScalar(u8, text, ':') orelse return null;
    const hours = std.fmt.parseInt(u8, text[1..colon], 10) catch return null;
    const minutes = std.fmt.parseInt(u8, text[colon + 1 ..], 10) catch return null;
    if (hours > 14 or minutes > 59) return null;
    const total: i64 = @as(i64, hours) * 60 + minutes;
    return if (text[0] == '-') -total else total;
}

/// `(n)` and `(n,m)` of a type.
fn modifier(self: *Translator, second: *?u16) Error!?u16 {
    if (!self.takeSymbol(.lparen)) return null;
    if (self.token().kind != .number) return self.syntax();
    const first = std.fmt.parseInt(u16, self.text(self.at), 10) catch return self.syntax();
    self.at += 1;
    if (self.takeSymbol(.comma)) {
        if (self.token().kind != .number) return self.syntax();
        second.* = std.fmt.parseInt(u16, self.text(self.at), 10) catch return self.syntax();
        self.at += 1;
    }
    try self.expectSymbol(.rparen);
    return first;
}

/// CAST's and CONVERT's type, applied to the last expression.
fn castTo(self: *Translator, value: Expr) Error!Expr {
    const start = value.start;
    const class = value.ty.class;
    var scale: ?u16 = null;
    if (self.isWord("SIGNED") or self.isWord("UNSIGNED")) {
        const unsigned = self.isWord("UNSIGNED");
        self.at += 1;
        if (!self.takeWord("INTEGER")) _ = self.takeWord("INT");
        // A string gives its integer prefix; other numbers are rounded.
        const text = class.textual() or class == .json or class == .binary;
        const source = value.literal;
        if (text and source != .string) {
            try self.convert(value, .number);
            _ = try self.wrap(start, self.len, "trunc(", ")");
        } else if (source == .string) {
            try self.convert(value, .numeric);
            _ = try self.wrap(start, self.len, "trunc(", ")");
        } else try self.convert(value, if (class == .param or class == .unknown or class == .null_value) .numeric else .number);
        if (unsigned) {
            _ = try self.wrap(start, self.len, "mod(round((", ")::numeric) + 18446744073709551616, 18446744073709551616)");
            return .{ .start = start, .ty = .{ .class = .decimal, .scale = 0 } };
        }
        if (class == .integer) return result(start, .integer);
        _ = try self.wrap(start, self.len, "(round((", ")::numeric))::bigint");
        return result(start, .integer);
    }
    if (self.takeWord("CHAR") or self.takeWord("NCHAR") or self.takeWord("CHARACTER")) {
        const length = try modifier(self, &scale);
        var collation = value.ty.collation;
        if (self.takeWord("CHARSET") or self.takeWords("CHARACTER", "SET")) {
            if (self.isWord("BINARY")) collation = .binary;
            self.at += 1;
        }
        try self.convert(value, .text);
        if (class == .param or class == .unknown) _ = try self.wrap(start, self.len, "(", ")::text");
        if (length) |count| {
            try self.insertAt(start, "left(");
            try self.print(", {d})", .{count});
        }
        return .{ .start = start, .ty = .{ .class = .string, .collation = collation } };
    }
    if (self.takeWord("BINARY")) {
        const length = try modifier(self, &scale);
        if (length != null) return self.unsupported("CAST to BINARY(n)");
        if (class == .binary) return result(start, .binary);
        try self.convert(value, .text);
        return .{ .start = start, .ty = .{ .class = .string, .collation = .binary } };
    }
    if (self.takeWord("DECIMAL") or self.takeWord("NUMERIC") or self.takeWord("DEC")) {
        const precision = try modifier(self, &scale) orelse 10;
        const places = scale orelse 0;
        try self.convert(value, .numeric);
        try self.insertAt(start, "(");
        try self.print(")::numeric({d},{d})", .{ precision, places });
        return .{ .start = start, .ty = .{ .class = .decimal, .scale = @intCast(@min(places, 100)) } };
    }
    if (self.takeWord("DOUBLE") or self.takeWord("REAL") or self.takeWord("FLOAT")) {
        _ = self.takeWord("PRECISION");
        _ = try modifier(self, &scale);
        try self.convert(value, .float);
        return result(start, .float);
    }
    if (self.takeWord("DATE")) {
        _ = try self.convertArgument(value, self.len, .date);
        return result(start, .date);
    }
    if (self.takeWord("DATETIME") or self.takeWord("TIMESTAMP")) {
        const digits = try modifier(self, &scale) orelse 0;
        _ = try self.convertArgument(value, self.len, .datetime);
        try self.insertAt(start, "(");
        try self.print(")::timestamp({d})", .{@min(digits, 6)});
        return moment(start, .datetime, @intCast(@min(digits, 6)));
    }
    if (self.takeWord("TIME")) {
        const digits = try modifier(self, &scale) orelse 0;
        _ = try self.convertArgument(value, self.len, .time);
        try self.insertAt(start, "(");
        try self.print(")::time({d})", .{@min(digits, 6)});
        return moment(start, .time, @intCast(@min(digits, 6)));
    }
    if (self.takeWord("YEAR")) {
        if (class.temporal()) {
            _ = try self.wrap(start, self.len, "(extract(year from ", "))::int");
        } else try self.convert(value, .integer);
        return result(start, .integer);
    }
    if (self.takeWord("JSON")) {
        if (class.textual() or class == .param or class == .unknown) try self.jsonDocument(value) else try self.convert(value, .json);
        return result(start, .json);
    }
    return self.syntax();
}

/// GROUP_CONCAT([DISTINCT] e, ... [ORDER BY ...] [SEPARATOR 's']).
fn groupConcat(self: *Translator, start: usize) Error!Expr {
    enterAggregate(self);
    defer leaveAggregate(self);
    var args: Arguments = .{};
    try self.expectSymbol(.lparen);
    const distinct = self.takeWord("DISTINCT");
    const first_token = self.at;
    while (true) {
        try readOne(self, &args);
        if (!self.takeSymbol(.comma)) break;
    }
    const last_token = self.at;
    const ty = args.exprs[0].ty;
    const collation = collate(&args);
    if (distinct and args.count > 1) return self.unsupported("GROUP_CONCAT(DISTINCT) of several expressions");
    const folded = distinct and ty.class.textual() and ty.collation != .binary;
    const order_token = self.at;
    var descending = false;
    var ordered = false;
    if (self.takeWords("ORDER", "BY")) {
        ordered = true;
        if (distinct) {
            // DISTINCT keeps its values in the order of the value itself.
            const key = self.at;
            while (!self.isWord("ASC") and !self.isWord("DESC") and !self.isWord("SEPARATOR") and !self.isSymbol(.comma) and !(self.isSymbol(.rparen) and self.at - key >= last_token - first_token)) {
                if (self.token().kind == .end) return self.syntax();
                self.at += 1;
            }
            if (!self.sameTokens(first_token, last_token, key, self.at)) return self.unsupported("GROUP_CONCAT(DISTINCT) ordered by another expression");
            descending = self.takeWord("DESC");
            if (!descending) _ = self.takeWord("ASC");
            if (self.isSymbol(.comma)) return self.unsupported("GROUP_CONCAT(DISTINCT) ordered by several keys");
        } else while (true) {
            const from = self.len;
            _ = try self.expression();
            self.len = from;
            if (!self.takeWord("DESC")) _ = self.takeWord("ASC");
            if (!self.takeSymbol(.comma)) break;
        }
    }
    var separator_token: usize = 0;
    if (self.takeWord("SEPARATOR")) {
        if (self.token().kind != .string) return self.syntax();
        separator_token = self.at;
        self.at += 1;
    }
    try self.expectSymbol(.rparen);
    const after = self.at;
    if (distinct and !folded) {
        // Numbers and dates are told apart, and ordered, as they are.
        try convert(self, &args, 0, 'r');
        try build(self, start, &args, if (descending) "array_to_string(array_agg(DISTINCT $1 ORDER BY $1 DESC) FILTER (WHERE $1 IS NOT NULL), " else "array_to_string(array_agg(DISTINCT $1 ORDER BY $1) FILTER (WHERE $1 IS NOT NULL), ");
        try separator(self, separator_token);
        try self.put(")");
    } else {
        for (0..args.count) |index| try convert(self, &args, index, 't');
        if (folded) {
            // Equal strings are adjacent in this order; one of each stays.
            try build(self, start, &args, if (descending) "mysql_distinct(string_agg($1, chr(1) ORDER BY lower($1) DESC), " else "mysql_distinct(string_agg($1, chr(1) ORDER BY lower($1)), ");
            try separator(self, separator_token);
            try self.put(")");
        } else {
            var index = args.count;
            while (index > 1) {
                index -= 1;
                try self.insertAt(args.exprs[index].start, " || ");
            }
            try self.insertAt(start, "string_agg(");
            try self.put(", ");
            try separator(self, separator_token);
            if (ordered) {
                self.at = order_token + 2;
                try self.put(" ORDER BY ");
                while (true) {
                    try self.orderKey(try self.expression());
                    try self.direction(false);
                    if (!self.takeSymbol(.comma)) break;
                    try self.put(", ");
                }
                self.at = after;
            }
            try self.put(")");
        }
    }
    try self.insertAt(start, "left(");
    try self.print(", {d})", .{self.session.integerVariable("group_concat_max_len")});
    return .{ .start = start, .ty = .{ .class = .string, .collation = collation } };
}

fn separator(self: *Translator, token: usize) Error!void {
    if (token == 0) return self.put("','");
    // (stringAt's text is in `temp`, putString writes `out`)
    return self.putString(try self.stringAt(token));
}

// ---- JSON paths ---------------------------------------------------------

/// A literal path of plain members and array positions as a text[] literal
/// ('{a,0}'); null when it has wildcards or ranges. `members` tells whether
/// it names members only.
fn arrayPath(self: *Translator, token: usize, out: *dates.Writer, members: *bool) Error!?usize {
    const text = std.mem.trim(u8, try self.stringAt(token), " ");
    if (text.len == 0 or text[0] != '$') return self.fail(error.InvalidTextRepresentation, "Invalid JSON path expression. The error is around character position 1.", .{});
    var at: usize = 1;
    var count: usize = 0;
    members.* = true;
    out.byte('{');
    while (at < text.len) : (count += 1) {
        if (count != 0) out.byte(',');
        if (text[at] == '.') {
            at += 1;
            if (at == text.len) return self.fail(error.InvalidTextRepresentation, "Invalid JSON path expression.", .{});
            out.byte('"');
            if (text[at] == '"') {
                at += 1;
                while (at < text.len and text[at] != '"') : (at += 1) {
                    if (text[at] == '\\') return null;
                    out.byte(text[at]);
                }
                if (at == text.len) return self.fail(error.InvalidTextRepresentation, "Invalid JSON path expression.", .{});
                at += 1;
            } else {
                const start = at;
                while (at < text.len and text[at] != '.' and text[at] != '[') : (at += 1) {
                    if (text[at] == '*' or text[at] == ' ' or text[at] == '"') return null;
                    if (text[at] == '\\' or text[at] == '-') return self.fail(error.InvalidTextRepresentation, "Invalid JSON path expression. The error is around character position {d}.", .{at + 1});
                }
                if (at == start) return self.fail(error.InvalidTextRepresentation, "Invalid JSON path expression.", .{});
                out.text(text[start..at]);
            }
            out.byte('"');
        } else if (text[at] == '[') {
            const start = at + 1;
            at += 1;
            while (at < text.len and std.ascii.isDigit(text[at])) at += 1;
            if (at == start or at == text.len or text[at] != ']') return null;
            out.text(text[start..at]);
            at += 1;
            members.* = false;
        } else return null;
    }
    out.byte('}');
    if (out.full) return null;
    return count;
}

/// `document -> path` (and `->>`, which unquotes) for a literal path.
pub fn extractPath(self: *Translator, document: Expr, token: usize, unquote: bool) Error!Expr {
    const start = document.start;
    try self.jsonDocument(document);
    var buffer: [512]u8 = undefined;
    var path: dates.Writer = .{ .buffer = &buffer };
    var members = false;
    if (try arrayPath(self, token, &path, &members)) |count| {
        if (count == 0) {
            if (!unquote) return result(start, .json);
        } else if (members) {
            // An array has no members, a member of a member no wrapping:
            // the operator is MySQL's path exactly.
            try self.insertAt(start, "(");
            try self.put(" #> ");
            try self.putString(path.slice());
            try self.put(")");
            if (!unquote) return result(start, .json);
        } else try pathQuery(self, start, token, false);
    } else {
        var text: [512]u8 = undefined;
        const raw = try self.stringAt(token);
        if (raw.len > text.len) return self.unsupported("JSON path longer than 512 bytes");
        @memcpy(text[0..raw.len], raw);
        try pathQuery(self, start, token, functions.jsonPathWild(text[0..raw.len]));
    }
    if (!unquote) return result(start, .json);
    var args: Arguments = .{ .count = 1 };
    args.exprs[0] = .{ .start = start };
    args.ends[0] = self.len;
    // A JSON null is the text 'null'.
    try build(self, start, &args, "coalesce($1 #>> '{}', ($1)::text)");
    return result(start, .string);
}

/// Wraps the document in a jsonpath query.
fn pathQuery(self: *Translator, start: usize, token: usize, wild: bool) Error!void {
    var buffer: [768]u8 = undefined;
    var path: dates.Writer = .{ .buffer = &buffer };
    if (!functions.jsonPath(try self.stringAt(token), &path) or path.full) return self.fail(error.InvalidTextRepresentation, "Invalid JSON path expression.", .{});
    try self.insertAt(start, if (wild) "nullif(jsonb_path_query_array(" else "jsonb_path_query_first(");
    try self.put(", ");
    try self.putString(path.slice());
    try self.put(if (wild) ", '{}', true), '[]'::jsonb)" else ", '{}', true)");
}

/// The JSON functions that take paths beside a document.
fn jsonCall(self: *Translator, start: usize, set: bool, insert: bool, name: []const u8) Error!Expr {
    try self.expectSymbol(.lparen);
    const document = try self.expression();
    try self.jsonDocument(document);
    if (eql(name, "JSON_LENGTH") or eql(name, "JSON_KEYS")) {
        if (self.takeSymbol(.comma)) {
            if (self.token().kind != .string) return self.unsupported("JSON path that is not a literal");
            _ = try extractPath(self, .{ .start = start, .ty = .{ .class = .json } }, self.at, false);
            self.at += 1;
        }
        try self.expectSymbol(.rparen);
        var args: Arguments = .{ .count = 1 };
        args.exprs[0] = .{ .start = start };
        args.ends[0] = self.len;
        for (&rules) |*entry| if (eql(entry.name, name)) {
            try build(self, start, &args, entry.text);
            return result(start, entry.class);
        };
        unreachable;
    }
    if (eql(name, "JSON_CONTAINS")) {
        try self.expectSymbol(.comma);
        const middle = self.len;
        const value = try self.expression();
        try self.jsonDocument(value);
        const made = self.len - middle;
        if (self.takeSymbol(.comma)) {
            if (self.token().kind != .string) return self.unsupported("JSON path that is not a literal");
            // The path belongs to the document: put it last meanwhile.
            std.mem.rotate(u8, self.out[start..self.len], middle - start);
            _ = try extractPath(self, .{ .start = start + made, .ty = .{ .class = .json } }, self.at, false);
            self.at += 1;
            try self.insertAt(start + made, " <@ ");
        } else {
            try self.insertAt(middle, " @> ");
        }
        try self.expectSymbol(.rparen);
        try self.insertAt(start, "(");
        try self.put(")");
        return result(start, .boolean);
    }
    if (eql(name, "JSON_CONTAINS_PATH")) {
        try self.expectSymbol(.comma);
        if (self.token().kind != .string) return self.unsupported("JSON_CONTAINS_PATH mode that is not a literal");
        const all = eql(try self.stringAt(self.at), "all");
        self.at += 1;
        const size = self.len - start;
        var copy: [1024]u8 = undefined;
        if (size > copy.len) return self.unsupported("JSON_CONTAINS_PATH of a long expression");
        @memcpy(copy[0..size], self.out[start..self.len]);
        self.len = start;
        try self.put("(");
        var count: usize = 0;
        while (self.takeSymbol(.comma)) : (count += 1) {
            if (self.token().kind != .string) return self.unsupported("JSON path that is not a literal");
            if (count != 0) try self.put(if (all) " AND " else " OR ");
            var buffer: [768]u8 = undefined;
            var path: dates.Writer = .{ .buffer = &buffer };
            if (!functions.jsonPath(try self.stringAt(self.at), &path) or path.full) return self.fail(error.InvalidTextRepresentation, "Invalid JSON path expression.", .{});
            self.at += 1;
            try self.put("jsonb_path_exists(");
            try self.put(copy[0..size]);
            try self.put(", ");
            try self.putString(path.slice());
            try self.put(", '{}', true)");
        }
        try self.expectSymbol(.rparen);
        if (count == 0) return self.syntax();
        try self.put(")");
        return result(start, .boolean);
    }
    const remove = eql(name, "JSON_REMOVE");
    const append = eql(name, "JSON_ARRAY_APPEND");
    var count: usize = 0;
    while (self.takeSymbol(.comma)) : (count += 1) {
        if (self.token().kind != .string) return self.unsupported("JSON path that is not a literal");
        if (count == 4 and (insert or append)) return self.unsupported("JSON_INSERT or JSON_ARRAY_APPEND of more than four paths");
        var buffer: [512]u8 = undefined;
        var path: dates.Writer = .{ .buffer = &buffer };
        var members = false;
        const steps = try arrayPath(self, self.at, &path, &members) orelse return self.unsupported("wildcard in a path that is changed");
        if (steps == 0) return self.unsupported("change of the JSON path '$'");
        self.at += 1;
        if (remove) {
            try self.insertAt(start, "(");
            try self.put(" #- ");
            try self.putString(path.slice());
            try self.put(")");
            continue;
        }
        try self.expectSymbol(.comma);
        // Arguments: the document so far, the path, the value.
        var args: Arguments = .{ .count = 3 };
        args.exprs[0] = .{ .start = start };
        args.ends[0] = self.len;
        args.exprs[1] = .{ .start = self.len };
        try self.putString(path.slice());
        args.ends[1] = self.len;
        args.exprs[2] = try self.expression();
        args.ends[2] = self.len;
        try convert(self, &args, 2, 'J');
        try build(self, start, &args, if (append)
            "(CASE WHEN $1 #> $2 IS NULL THEN $1 ELSE jsonb_set($1, $2, CASE WHEN jsonb_typeof($1 #> $2) = 'array' THEN ($1 #> $2) || jsonb_build_array($3) ELSE jsonb_build_array($1 #> $2, $3) END, false) END)"
        else if (insert)
            "(CASE WHEN $1 #> $2 IS NULL THEN jsonb_set($1, $2, $3, true) ELSE $1 END)"
        else if (set)
            "jsonb_set($1, $2, $3, true)"
        else
            "jsonb_set($1, $2, $3, false)");
    }
    try self.expectSymbol(.rparen);
    if (count == 0) return wrongCount(self, name);
    return result(start, .json);
}
