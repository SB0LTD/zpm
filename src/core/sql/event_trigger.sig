//! Event triggers (PostgreSQL's event_trigger.c and cmdtaglist.h): the
//! events, the command tags a WHEN TAG IN filter may name, and the tag of
//! a statement from its leading words (CreateCommandTag for the commands
//! event triggers fire on). Pure data and text scanning, no allocation.

const types = @import("types.sig");

pub const type_oid: u32 = 3838;
/// pg_event_trigger's pg_class OID (pg_description.classoid).
pub const class_oid: u32 = 3466;

pub const Event = enum(u8) { ddl_command_start = 0, ddl_command_end = 1, sql_drop = 2, table_rewrite = 3, login = 4 };

pub fn eventByName(name: []const u8) ?Event {
    inline for (@typeInfo(Event).@"enum".field_names) |field| {
        if (types.same(name, field)) return @field(Event, field);
    }
    return null;
}

pub fn eventName(event: Event) []const u8 {
    return @tagName(event);
}

/// pg_event_trigger.evtenabled: origin (O), replica (R), always (A),
/// disabled (D).
pub const enabled_origin: u8 = 'O';
pub const enabled_replica: u8 = 'R';
pub const enabled_always: u8 = 'A';
pub const enabled_disabled: u8 = 'D';

/// Object.flags of an event trigger: the event in the low byte, the
/// evtenabled character in the next.
pub fn packFlags(event: Event, enabled: u8) u32 {
    return @as(u32, @intFromEnum(event)) | (@as(u32, enabled) << 8);
}

pub fn flagsEvent(flags: u32) ?Event {
    const raw: u8 = @truncate(flags);
    if (raw > @intFromEnum(Event.login)) return null;
    return @enumFromInt(raw);
}

pub fn flagsEnabled(flags: u32) u8 {
    return @truncate(flags >> 8);
}

pub fn validFlags(flags: u32) bool {
    if (flags >> 16 != 0 or flagsEvent(flags) == null) return false;
    const enabled = flagsEnabled(flags);
    return enabled == enabled_origin or enabled == enabled_replica or enabled == enabled_always or enabled == enabled_disabled;
}

/// Command tags event triggers fire for (cmdtaglist.h, event_trigger_ok).
pub const supported_tags = [_][]const u8{
    "ALTER ACCESS METHOD",            "ALTER AGGREGATE",                 "ALTER CAST",                      "ALTER COLLATION",
    "ALTER CONSTRAINT",               "ALTER CONVERSION",                "ALTER DEFAULT PRIVILEGES",        "ALTER DOMAIN",
    "ALTER EXTENSION",                "ALTER FOREIGN DATA WRAPPER",      "ALTER FOREIGN TABLE",             "ALTER FUNCTION",
    "ALTER INDEX",                    "ALTER LANGUAGE",                  "ALTER LARGE OBJECT",              "ALTER MATERIALIZED VIEW",
    "ALTER OPERATOR",                 "ALTER OPERATOR CLASS",            "ALTER OPERATOR FAMILY",           "ALTER POLICY",
    "ALTER PROCEDURE",                "ALTER PUBLICATION",               "ALTER ROUTINE",                   "ALTER RULE",
    "ALTER SCHEMA",                   "ALTER SEQUENCE",                  "ALTER SERVER",                    "ALTER STATISTICS",
    "ALTER SUBSCRIPTION",             "ALTER TABLE",                     "ALTER TEXT SEARCH CONFIGURATION", "ALTER TEXT SEARCH DICTIONARY",
    "ALTER TEXT SEARCH PARSER",       "ALTER TEXT SEARCH TEMPLATE",      "ALTER TRANSFORM",                 "ALTER TRIGGER",
    "ALTER TYPE",                     "ALTER USER MAPPING",              "ALTER VIEW",                      "COMMENT",
    "CREATE ACCESS METHOD",           "CREATE AGGREGATE",                "CREATE CAST",                     "CREATE COLLATION",
    "CREATE CONSTRAINT",              "CREATE CONVERSION",               "CREATE DOMAIN",                   "CREATE EXTENSION",
    "CREATE FOREIGN DATA WRAPPER",    "CREATE FOREIGN TABLE",            "CREATE FUNCTION",                 "CREATE INDEX",
    "CREATE LANGUAGE",                "CREATE MATERIALIZED VIEW",        "CREATE OPERATOR",                 "CREATE OPERATOR CLASS",
    "CREATE OPERATOR FAMILY",         "CREATE POLICY",                   "CREATE PROCEDURE",                "CREATE PUBLICATION",
    "CREATE ROUTINE",                 "CREATE RULE",                     "CREATE SCHEMA",                   "CREATE SEQUENCE",
    "CREATE SERVER",                  "CREATE STATISTICS",               "CREATE SUBSCRIPTION",             "CREATE TABLE",
    "CREATE TABLE AS",                "CREATE TEXT SEARCH CONFIGURATION", "CREATE TEXT SEARCH DICTIONARY",  "CREATE TEXT SEARCH PARSER",
    "CREATE TEXT SEARCH TEMPLATE",    "CREATE TRANSFORM",                "CREATE TRIGGER",                  "CREATE TYPE",
    "CREATE USER MAPPING",            "CREATE VIEW",                     "DROP ACCESS METHOD",              "DROP AGGREGATE",
    "DROP CAST",                      "DROP COLLATION",                  "DROP CONSTRAINT",                 "DROP CONVERSION",
    "DROP DOMAIN",                    "DROP EXTENSION",                  "DROP FOREIGN DATA WRAPPER",       "DROP FOREIGN TABLE",
    "DROP FUNCTION",                  "DROP INDEX",                      "DROP LANGUAGE",                   "DROP MATERIALIZED VIEW",
    "DROP OPERATOR",                  "DROP OPERATOR CLASS",             "DROP OPERATOR FAMILY",            "DROP OWNED",
    "DROP POLICY",                    "DROP PROCEDURE",                  "DROP PUBLICATION",                "DROP ROUTINE",
    "DROP RULE",                      "DROP SCHEMA",                     "DROP SEQUENCE",                   "DROP SERVER",
    "DROP STATISTICS",                "DROP SUBSCRIPTION",               "DROP TABLE",                      "DROP TEXT SEARCH CONFIGURATION",
    "DROP TEXT SEARCH DICTIONARY",    "DROP TEXT SEARCH PARSER",         "DROP TEXT SEARCH TEMPLATE",       "DROP TRANSFORM",
    "DROP TRIGGER",                   "DROP TYPE",                       "DROP USER MAPPING",               "DROP VIEW",
    "GRANT",                          "IMPORT FOREIGN SCHEMA",           "LOGIN",                           "REFRESH MATERIALIZED VIEW",
    "REINDEX",                        "REVOKE",                          "SECURITY LABEL",                  "SELECT INTO",
};

/// Recognized command tags event triggers do not support: global objects,
/// event triggers themselves and the commands that are not DDL.
pub const other_tags = [_][]const u8{
    "ALTER DATABASE",     "ALTER EVENT TRIGGER", "ALTER ROLE",        "ALTER SYSTEM",      "ALTER TABLESPACE",
    "ANALYZE",            "BEGIN",               "CALL",              "CHECKPOINT",        "CLOSE CURSOR",
    "CLOSE CURSOR ALL",   "CLUSTER",             "COMMIT",            "COMMIT PREPARED",   "COPY",
    "COPY FROM",          "CREATE DATABASE",     "CREATE EVENT TRIGGER", "CREATE ROLE",    "CREATE TABLESPACE",
    "DEALLOCATE",         "DEALLOCATE ALL",      "DECLARE CURSOR",    "DELETE",            "DISCARD",
    "DISCARD ALL",        "DISCARD PLANS",       "DISCARD SEQUENCES", "DISCARD TEMP",      "DO",
    "DROP DATABASE",      "DROP EVENT TRIGGER",  "DROP ROLE",         "DROP TABLESPACE",   "EXECUTE",
    "EXPLAIN",            "FETCH",               "GRANT ROLE",        "INSERT",            "LISTEN",
    "LOAD",               "LOCK TABLE",          "MERGE",             "MOVE",              "NOTIFY",
    "PREPARE",            "PREPARE TRANSACTION", "REASSIGN OWNED",    "RELEASE",           "RESET",
    "REVOKE ROLE",        "ROLLBACK",            "ROLLBACK PREPARED", "SAVEPOINT",         "SELECT",
    "SELECT FOR KEY SHARE", "SELECT FOR NO KEY UPDATE", "SELECT FOR SHARE", "SELECT FOR UPDATE", "SET",
    "SET CONSTRAINTS",    "SHOW",                "START TRANSACTION", "TRUNCATE TABLE",    "UNLISTEN",
    "UPDATE",             "VACUUM",              "WAIT",
};

pub const TagCheck = enum { unknown, unsupported, supported };

/// A WHEN TAG IN value (any case): unknown, recognized without event
/// trigger support, or supported. `upper` receives the canonical tag.
pub fn checkTag(text: []const u8, upper: []u8) struct { check: TagCheck, len: usize } {
    if (text.len > upper.len) return .{ .check = .unknown, .len = 0 };
    for (text, 0..) |byte, index| upper[index] = if (byte >= 'a' and byte <= 'z') byte - 32 else byte;
    const canonical = upper[0..text.len];
    for (supported_tags) |tag| if (types.same(tag, canonical)) return .{ .check = .supported, .len = text.len };
    for (other_tags) |tag| if (types.same(tag, canonical)) return .{ .check = .unsupported, .len = text.len };
    return .{ .check = .unknown, .len = text.len };
}

const word_capacity = 8;
const Words = struct {
    bytes: [96]u8 = undefined,
    starts: [word_capacity]u8 = undefined,
    lens: [word_capacity]u8 = undefined,
    count: usize = 0,
    /// Source offset after the last word read.
    end: usize = 0,

    fn word(self: *const Words, index: usize) []const u8 {
        return self.bytes[self.starts[index]..][0..self.lens[index]];
    }

    fn is(self: *const Words, index: usize, text: []const u8) bool {
        return index < self.count and types.same(self.word(index), text);
    }
};

fn skipSpace(source: []const u8, start: usize) usize {
    var at = start;
    while (at < source.len) {
        const byte = source[at];
        if (byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r' or byte == '\x0c') {
            at += 1;
        } else if (byte == '-' and at + 1 < source.len and source[at + 1] == '-') {
            while (at < source.len and source[at] != '\n') at += 1;
        } else if (byte == '/' and at + 1 < source.len and source[at + 1] == '*') {
            var depth: usize = 0;
            while (at + 1 < source.len) {
                if (source[at] == '/' and source[at + 1] == '*') {
                    depth += 1;
                    at += 2;
                } else if (source[at] == '*' and source[at + 1] == '/') {
                    depth -= 1;
                    at += 2;
                    if (depth == 0) break;
                } else at += 1;
            }
            if (depth != 0) return source.len;
        } else break;
    }
    return at;
}

fn wordByte(byte: u8) bool {
    return (byte >= 'a' and byte <= 'z') or (byte >= 'A' and byte <= 'Z') or byte == '_' or (byte >= '0' and byte <= '9');
}

/// The leading keywords of a statement, upper-cased (an identifier ends
/// the list where it is not a keyword the tags use: callers match prefixes).
fn leadingWords(source: []const u8) Words {
    var out: Words = .{};
    var used: usize = 0;
    var at = skipSpace(source, 0);
    while (out.count < word_capacity and at < source.len and wordByte(source[at])) {
        const start = at;
        while (at < source.len and wordByte(source[at])) at += 1;
        const len = at - start;
        if (len > 32 or used + len > out.bytes.len) break;
        for (source[start..at], 0..) |byte, index| out.bytes[used + index] = if (byte >= 'a' and byte <= 'z') byte - 32 else byte;
        out.starts[out.count] = @intCast(used);
        out.lens[out.count] = @intCast(len);
        out.count += 1;
        used += len;
        out.end = at;
        at = skipSpace(source, at);
    }
    return out;
}

/// Whether word `wanted` (upper case) appears outside parentheses, quotes
/// and comments from `from` on.
fn topLevelWord(source: []const u8, from: usize, wanted: []const u8) bool {
    var at = from;
    var depth: usize = 0;
    while (at < source.len) {
        at = skipSpace(source, at);
        if (at >= source.len) break;
        const byte = source[at];
        if (byte == '(') {
            depth += 1;
            at += 1;
        } else if (byte == ')') {
            if (depth > 0) depth -= 1;
            at += 1;
        } else if (byte == '\'' or byte == '"') {
            at += 1;
            while (at < source.len) : (at += 1) {
                if (source[at] != byte) continue;
                if (at + 1 < source.len and source[at + 1] == byte) {
                    at += 1;
                    continue;
                }
                break;
            }
            at += 1;
        } else if (wordByte(byte)) {
            const start = at;
            while (at < source.len and wordByte(source[at])) at += 1;
            if (depth == 0 and types.keyword(source[start..at], wanted)) return true;
        } else at += 1;
    }
    return false;
}

/// The command tag of a DDL statement event triggers fire for, or null
/// (other statements, global objects, event triggers themselves).
pub fn commandTag(source: []const u8) ?[]const u8 {
    const words = leadingWords(source);
    if (words.count == 0) return null;
    var buffer: [80]u8 = undefined;
    var len: usize = 0;
    const verb = words.word(0);
    var next: usize = 1;
    if (types.same(verb, "CREATE")) {
        if (words.is(1, "OR") and words.is(2, "REPLACE")) next = 3;
        while (next < words.count) : (next += 1) {
            const w = words.word(next);
            const modifier = types.same(w, "TEMP") or types.same(w, "TEMPORARY") or types.same(w, "UNLOGGED") or types.same(w, "GLOBAL") or
                types.same(w, "LOCAL") or types.same(w, "UNIQUE") or types.same(w, "DEFAULT") or types.same(w, "TRUSTED") or
                types.same(w, "PROCEDURAL") or types.same(w, "RECURSIVE") or (types.same(w, "CONSTRAINT") and words.is(next + 1, "TRIGGER"));
            if (!modifier) break;
        }
        if (words.is(next, "USER") and !words.is(next + 1, "MAPPING")) return null;
        if (words.is(next, "GROUP")) return null;
        if (words.is(next, "TABLE") and topLevelWord(source, words.end, "AS")) return "CREATE TABLE AS";
    } else if (types.same(verb, "ALTER") or types.same(verb, "DROP")) {
        if (words.is(1, "USER") and !words.is(2, "MAPPING")) return null;
        if (words.is(1, "GROUP")) return null;
    } else if (types.same(verb, "GRANT") or types.same(verb, "REVOKE")) {
        // GRANT role TO role is GRANT ROLE (no event triggers).
        if (!topLevelWord(source, 0, "ON")) return null;
        return if (types.same(verb, "GRANT")) "GRANT" else "REVOKE";
    } else if (types.same(verb, "COMMENT")) {
        // Shared objects and event triggers fire none
        // (EventTriggerSupportsObjectType).
        if (words.is(2, "DATABASE") or words.is(2, "ROLE") or words.is(2, "TABLESPACE") or (words.is(2, "EVENT") and words.is(3, "TRIGGER"))) return null;
        return "COMMENT";
    } else if (types.same(verb, "REINDEX")) {
        return "REINDEX";
    } else if (!types.same(verb, "REFRESH") and !types.same(verb, "SECURITY") and !types.same(verb, "IMPORT")) return null;
    @memcpy(buffer[0..verb.len], verb);
    len = verb.len;
    var best: ?[]const u8 = null;
    var index = next;
    while (index < words.count) : (index += 1) {
        const w = words.word(index);
        if (len + 1 + w.len > buffer.len) break;
        buffer[len] = ' ';
        @memcpy(buffer[len + 1 ..][0..w.len], w);
        len += 1 + w.len;
        for (supported_tags) |tag| if (types.same(tag, buffer[0..len])) {
            best = tag;
        };
        for (other_tags) |tag| if (types.same(tag, buffer[0..len])) {
            best = null;
            return null;
        };
    }
    return best;
}

/// Tags whose commands can drop objects (sql_drop fires when they did).
pub fn dropping(tag: []const u8) bool {
    return (tag.len > 5 and types.same(tag[0..5], "DROP ")) or types.same(tag, "ALTER TABLE") or types.same(tag, "ALTER DOMAIN") or
        types.same(tag, "ALTER FOREIGN TABLE") or types.same(tag, "ALTER TYPE") or types.same(tag, "REVOKE") or types.same(tag, "ALTER POLICY");
}

/// Whether a comma-separated evttags list names `tag` (empty: every tag).
pub fn tagsMatch(list: []const u8, tag: []const u8) bool {
    if (list.len == 0) return true;
    var at: usize = 0;
    while (at <= list.len) {
        var end = at;
        while (end < list.len and list[end] != ',') end += 1;
        if (types.same(list[at..end], tag)) return true;
        at = end + 1;
    }
    return false;
}

/// Tags a table_rewrite event trigger may filter on (table_rewrite_ok).
pub fn tableRewriteTag(tag: []const u8) bool {
    return types.same(tag, "ALTER TABLE") or types.same(tag, "ALTER TYPE") or types.same(tag, "ALTER MATERIALIZED VIEW");
}
