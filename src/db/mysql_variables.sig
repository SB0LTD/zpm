//! Statements about the connection itself, which the wire layer answers.
//!
//! What belongs to the protocol never reaches the SQL engine: the
//! connection's character sets (SET NAMES and the character_set_*
//! variables), KILL, LOAD DATA LOCAL, the diagnostics of the previous
//! statement, and `SELECT @@variable` lists that name nothing but variables
//! this layer knows the true value of. Everything else, a mixed list
//! included, is the engine's statement, unchanged.
const std = @import("std");
const values = @import("mysql_values.sig");
const Words = values.Words;

/// The character sets of a connection (SET NAMES).
pub const Charsets = struct {
    client: values.Charset = .utf8mb4,
    connection: *const values.Collation = &values.collations[0],
    /// Null: SET character_set_results = NULL, results are not converted.
    results: ?*const values.Collation = &values.collations[0],

    pub fn all(collation: *const values.Collation) Charsets {
        return .{ .client = collation.charset, .connection = collation, .results = collation };
    }
};

pub const Kill = struct { id: u64, query_only: bool };

/// KILL [CONNECTION | QUERY] id.
pub fn kill(source: []const u8) ?Kill {
    var words: Words = .{ .source = source };
    if (!words.is("kill")) return null;
    const query_only = words.is("query");
    if (!query_only) _ = words.is("connection");
    const id = std.fmt.parseInt(u64, words.next(), 10) catch return null;
    return if (words.done()) .{ .id = id, .query_only = query_only } else null;
}

/// LOAD DATA [LOW_PRIORITY | CONCURRENT] LOCAL ... or LOAD XML ... LOCAL.
pub fn localInfile(source: []const u8) bool {
    var words: Words = .{ .source = source };
    if (!words.is("load")) return false;
    if (!words.is("data") and !words.is("xml")) return false;
    if (!words.is("low_priority")) _ = words.is("concurrent");
    return words.is("local");
}

pub const Diagnostics = enum { warnings, errors, warning_count, error_count };

/// SHOW WARNINGS, SHOW ERRORS (with an optional LIMIT) and
/// SHOW COUNT(*) WARNINGS | ERRORS.
pub fn diagnostics(source: []const u8) ?Diagnostics {
    var words: Words = .{ .source = source };
    if (!words.is("show")) return null;
    if (words.is("count")) {
        if (!words.is("(") or !words.is("*") or !words.is(")")) return null;
        const which: Diagnostics = if (words.is("warnings")) .warning_count else if (words.is("errors")) .error_count else return null;
        return if (words.done()) which else null;
    }
    const which: Diagnostics = if (words.is("warnings")) .warnings else if (words.is("errors")) .errors else return null;
    if (words.is("limit")) {
        // One row at most is ever listed: only LIMIT 0 would differ.
        const count = std.fmt.parseInt(u64, words.next(), 10) catch return null;
        if (count == 0) return null;
    }
    return if (words.done()) which else null;
}

/// A SET of the connection's character sets. `rest` holds the assignments
/// after it that are not this layer's (`SET NAMES utf8mb4, sql_mode = ''`).
pub const Change = struct { charsets: Charsets, rest: []const u8 = "" };
pub const Outcome = union(enum) {
    none,
    change: Change,
    unknown_charset: []const u8,
    unknown_collation: []const u8,
    mismatch,
};

pub fn charsetChange(source: []const u8, current: *const Charsets, initial: *const Charsets) Outcome {
    var words: Words = .{ .source = source };
    if (!words.is("set")) return .none;
    var out: Change = .{ .charsets = current.* };
    if (words.is("names")) {
        const word = words.next();
        if (std.ascii.eqlIgnoreCase(word, "default")) {
            out.charsets = initial.*;
        } else {
            const name = values.unquoted(word) orelse return .none;
            if (name.len == 0) return .none;
            const charset = values.charsetByName(name) orelse return .{ .unknown_charset = name };
            var collation = values.defaultCollation(charset);
            if (words.is("collate")) {
                const wanted = values.unquoted(words.next()) orelse return .none;
                collation = values.collationByName(wanted) orelse return .{ .unknown_collation = wanted };
                if (collation.charset != charset) return .mismatch;
            }
            out.charsets = .all(collation);
        }
        if (words.is(",")) {
            out.rest = words.source[words.position..];
            return .{ .change = out };
        }
        return if (words.done()) .{ .change = out } else .none;
    }
    const start = words.position;
    if (words.is("charset") or (words.is("character") and words.is("set"))) {
        const word = words.next();
        if (std.ascii.eqlIgnoreCase(word, "default")) {
            out.charsets = initial.*;
        } else {
            const name = values.unquoted(word) orelse return .none;
            const charset = values.charsetByName(name) orelse return .{ .unknown_charset = name };
            // SET CHARACTER SET keeps the connection's own at the
            // database's: utf8mb4.
            out.charsets = .{ .client = charset, .results = values.defaultCollation(charset) };
        }
        return if (words.done()) .{ .change = out } else .none;
    }
    words.position = start;
    // A list of assignments, every one about character sets.
    while (true) {
        const name = variableName(&words) orelse return .none;
        if (!assigned(&words)) return .none;
        const value = values.unquoted(words.next()) orelse return .none;
        const is_client = std.ascii.eqlIgnoreCase(name, "character_set_client");
        const is_connection = std.ascii.eqlIgnoreCase(name, "character_set_connection");
        if (is_client or is_connection or std.ascii.eqlIgnoreCase(name, "character_set_results")) {
            if (!is_client and !is_connection and std.ascii.eqlIgnoreCase(value, "null")) {
                out.charsets.results = null;
            } else {
                const charset = values.charsetByName(value) orelse return if (literal(value)) .{ .unknown_charset = value } else .none;
                const collation = values.defaultCollation(charset);
                if (is_client) out.charsets.client = charset else if (is_connection) out.charsets.connection = collation else out.charsets.results = collation;
            }
        } else if (std.ascii.eqlIgnoreCase(name, "collation_connection")) {
            out.charsets.connection = values.collationByName(value) orelse return if (literal(value)) .{ .unknown_collation = value } else .none;
        } else return .none;
        if (words.done()) return .{ .change = out };
        if (!words.is(",")) return .none;
    }
}

/// Whether `value` can only be a name, not the start of an expression.
fn literal(value: []const u8) bool {
    return value.len != 0 and std.ascii.isAlphabetic(value[0]);
}

/// The session variable of an assignment: `name`, `SESSION name`,
/// `@@name` or `@@session.name`. Null for a global or a user variable.
fn variableName(words: *Words) ?[]const u8 {
    if (words.is("@")) {
        if (!words.is("@")) return null;
        const name = words.next();
        if (!words.is(".")) return name;
        return if (sessionScope(name)) words.next() else null;
    }
    const name = words.next();
    return if (sessionScope(name)) words.next() else if (name.len != 0) name else null;
}

fn sessionScope(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "session") or std.ascii.eqlIgnoreCase(name, "local");
}

fn assigned(words: *Words) bool {
    if (words.is("=")) return true;
    return words.is(":") and words.is("=");
}

/// One `name = value` of a SET whose assignments are all single words.
pub const Assignment = struct { name: []const u8, value: []const u8 };

pub const Assignments = struct {
    words: Words,
    started: bool = false,

    /// Null when `source` is no SET statement.
    pub fn init(source: []const u8) ?Assignments {
        var words: Words = .{ .source = source };
        return if (words.is("set")) .{ .words = words } else null;
    }

    /// The next assignment, null at the end, error.Other when the statement
    /// has a part this layer does not read.
    pub fn next(self: *Assignments) error{Other}!?Assignment {
        if (self.started) {
            if (self.words.done()) return null;
            if (!self.words.is(",")) return error.Other;
        }
        self.started = true;
        const name = variableName(&self.words) orelse return error.Other;
        if (!assigned(&self.words)) return error.Other;
        const value = values.unquoted(self.words.next()) orelse return error.Other;
        return .{ .name = name, .value = value };
    }
};

/// One output column of `SELECT @@a, @@session.b AS c`.
pub const Item = struct { variable: []const u8, name: []const u8 };

/// Reads a select list of nothing but system variables into `out`. Null for
/// any other statement.
pub fn selection(source: []const u8, out: []Item) ?[]const Item {
    var words: Words = .{ .source = source };
    if (!words.is("select")) return null;
    var count: usize = 0;
    while (true) {
        const rest = values.body(words.source[words.position..]);
        const start = words.source.len - rest.len;
        if (!words.is("@") or !words.is("@")) return null;
        var variable = words.next();
        if (words.is(".")) {
            if (!sessionScope(variable) and !std.ascii.eqlIgnoreCase(variable, "global")) return null;
            variable = words.next();
        }
        if (variable.len == 0 or variable[0] == '`' or count == out.len) return null;
        var name = words.source[start..words.position];
        const before = words.position;
        if (words.is("as")) {
            name = values.unquoted(words.next()) orelse return null;
        } else {
            const next = words.next();
            words.position = before;
            // An alias without AS is a name of its own.
            if (next.len != 0 and (std.ascii.isAlphabetic(next[0]) or next[0] == '`' or next[0] == '\'' or next[0] == '"') and !std.ascii.eqlIgnoreCase(next, "limit")) {
                name = values.unquoted(next) orelse return null;
                _ = words.next();
            }
        }
        if (name.len == 0) return null;
        out[count] = .{ .variable = variable, .name = name };
        count += 1;
        if (!words.is(",")) break;
    }
    if (words.is("limit") and !words.is("1")) return null;
    return if (words.done()) out[0..count] else null;
}

pub const Value = union(enum) {
    null_value,
    text: []const u8,
    integer: u64,
};

/// No statement and no idle connection is timed out by this layer's
/// variables: MySQL's largest timeout, one year.
const no_timeout: u64 = 31536000;

/// The value of a variable that is the same for every session of this
/// server. The session's own values are the caller's.
pub fn constant(name: []const u8) ?Value {
    const Known = struct { []const u8, Value };
    const known = [_]Known{
        .{ "version_comment", .{ .text = "RamSQL" } },
        .{ "version_compile_os", .{ .text = @tagName(@import("builtin").os.tag) } },
        .{ "version_compile_machine", .{ .text = @tagName(@import("builtin").cpu.arch) } },
        .{ "protocol_version", .{ .integer = 10 } },
        .{ "license", .{ .text = "SB0 LTD RamSQL Source-Available License" } },
        .{ "auto_increment_increment", .{ .integer = 1 } },
        .{ "auto_increment_offset", .{ .integer = 1 } },
        .{ "character_set_server", .{ .text = "utf8mb4" } },
        .{ "character_set_database", .{ .text = "utf8mb4" } },
        .{ "character_set_system", .{ .text = "utf8mb3" } },
        .{ "character_set_filesystem", .{ .text = "binary" } },
        .{ "collation_server", .{ .text = values.collations[0].name } },
        .{ "collation_database", .{ .text = values.collations[0].name } },
        .{ "init_connect", .{ .text = "" } },
        .{ "interactive_timeout", .{ .integer = no_timeout } },
        .{ "wait_timeout", .{ .integer = no_timeout } },
        .{ "net_read_timeout", .{ .integer = no_timeout } },
        .{ "net_write_timeout", .{ .integer = no_timeout } },
        .{ "performance_schema", .{ .integer = 0 } },
        .{ "local_infile", .{ .integer = 0 } },
        .{ "foreign_key_checks", .{ .integer = 1 } },
        .{ "unique_checks", .{ .integer = 1 } },
        .{ "sql_auto_is_null", .{ .integer = 0 } },
        .{ "sql_safe_updates", .{ .integer = 0 } },
        .{ "big_tables", .{ .integer = 0 } },
    };
    for (&known) |*entry| if (std.ascii.eqlIgnoreCase(entry[0], name)) return entry[1];
    return null;
}

/// Whether setting a variable to `value` keeps the value it has.
pub fn unchanged(current: Value, value: []const u8) bool {
    return switch (current) {
        .null_value => std.ascii.eqlIgnoreCase(value, "null"),
        .text => |text| std.ascii.eqlIgnoreCase(text, value),
        .integer => |number| if (boolean(value)) |set| number == @intFromBool(set) else (std.fmt.parseInt(u64, value, 10) catch return false) == number,
    };
}

/// ON / OFF / TRUE / FALSE / 1 / 0.
pub fn boolean(value: []const u8) ?bool {
    inline for (.{ "1", "on", "true" }) |word| if (std.ascii.eqlIgnoreCase(value, word)) return true;
    inline for (.{ "0", "off", "false" }) |word| if (std.ascii.eqlIgnoreCase(value, word)) return false;
    return null;
}
