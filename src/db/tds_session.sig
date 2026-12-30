//! Session statements a SQL Server client sends around its queries: SET
//! options, transaction words and the split of a batch into statements.
//!
//! Drivers send their options in one batch, often without semicolons
//! (tedious, SSMS). Each option is one of:
//! - honoured (NOCOUNT, TEXTSIZE, LOCK_TIMEOUT, isolation level, ...);
//! - accepted because RAMSQL already behaves so (ANSI_NULLS ON, ...);
//! - refused, when saying yes would be untrue (ANSI_NULLS OFF, ...).
//! An option this file does not know goes to the engine unchanged.
const wire = @import("tds_wire.sig");

pub const Isolation = enum { read_uncommitted, read_committed, repeatable_read, serializable, snapshot };
pub const DateOrder = enum { mdy, dmy, ymd };

pub const Action = union(enum) {
    /// Statements are described, not run.
    format_only: bool,
    /// Answers name the tables and keys behind their columns.
    no_browsetable: bool,
    /// RAMSQL already behaves so.
    accepted: void,
    nocount: bool,
    implicit_transactions: bool,
    cursor_close_on_commit: bool,
    text_size: usize,
    /// Milliseconds; null waits for ever.
    lock_timeout: ?u32,
    isolation: Isolation,
    date_order: DateOrder,
    /// The option exists and RAMSQL cannot honour this value.
    refused: []const u8,
};

pub const Setting = struct { action: Action, end: usize };

const Allowed = enum { on, off, either };
const Flag = struct { name: []const u8, allowed: Allowed };
/// Switches whose one value describes RAMSQL and whose other does not.
/// ARITHABORT: an overflow always ends the statement, which is both values
/// under ANSI_WARNINGS ON. XACT_ABORT: see docs (an error always dooms the
/// transaction, SQL Server's ON).
const flags = [_]Flag{
    .{ .name = "ansi_nulls", .allowed = .on },
    .{ .name = "ansi_null_dflt_on", .allowed = .on },
    .{ .name = "ansi_null_dflt_off", .allowed = .off },
    .{ .name = "ansi_padding", .allowed = .on },
    .{ .name = "ansi_warnings", .allowed = .on },
    .{ .name = "arithabort", .allowed = .either },
    .{ .name = "arithignore", .allowed = .off },
    .{ .name = "concat_null_yields_null", .allowed = .on },
    .{ .name = "quoted_identifier", .allowed = .on },
    .{ .name = "numeric_roundabort", .allowed = .off },
    .{ .name = "xact_abort", .allowed = .either },
    .{ .name = "forceplan", .allowed = .off },
    .{ .name = "noexec", .allowed = .off },
    .{ .name = "parseonly", .allowed = .off },
    .{ .name = "remote_proc_transactions", .allowed = .off },
    .{ .name = "showplan_all", .allowed = .off },
    .{ .name = "showplan_text", .allowed = .off },
    .{ .name = "showplan_xml", .allowed = .off },
};

/// Words, numbers and single symbols, past blanks and comments.
pub const Words = struct {
    source: []const u8,
    position: usize = 0,

    pub fn next(self: *Words) []const u8 {
        self.position = wire.skipBlank(self.source, self.position);
        const start = self.position;
        if (start == self.source.len) return "";
        while (self.position < self.source.len and (wire.nameByte(self.source[self.position]) or self.source[self.position] == '@')) self.position += 1;
        if (self.position == start) self.position += 1;
        return self.source[start..self.position];
    }

    pub fn peek(self: *const Words) []const u8 {
        var copy = self.*;
        return copy.next();
    }

    /// Consumes `word` when it comes next.
    pub fn take(self: *Words, word: []const u8) bool {
        var copy = self.*;
        if (!wire.equal(copy.next(), word)) return false;
        self.* = copy;
        return true;
    }
};

fn onOff(words: *Words) ?bool {
    if (words.take("on")) return true;
    if (words.take("off")) return false;
    return null;
}

fn numberOf(word: []const u8) ?u64 {
    if (word.len == 0 or word.len > 18) return null;
    var value: u64 = 0;
    for (word) |digit| {
        if (digit < '0' or digit > '9') return null;
        value = value * 10 + digit - '0';
    }
    return value;
}

/// One SET option at `start` (`source[start..]` begins with SET), or null:
/// not one this file knows, the engine decides.
pub fn parseSetting(source: []const u8, start: usize) ?Setting {
    var words: Words = .{ .source = source, .position = start };
    if (!words.take("set")) return null;
    const name = words.next();
    if (wire.equal(name, "nocount")) {
        const value = onOff(&words) orelse return null;
        return .{ .action = .{ .nocount = value }, .end = words.position };
    }
    if (wire.equal(name, "fmtonly")) {
        const value = onOff(&words) orelse return null;
        return .{ .action = .{ .format_only = value }, .end = words.position };
    }
    if (wire.equal(name, "no_browsetable")) {
        const value = onOff(&words) orelse return null;
        return .{ .action = .{ .no_browsetable = value }, .end = words.position };
    }
    if (wire.equal(name, "implicit_transactions")) {
        const value = onOff(&words) orelse return null;
        return .{ .action = .{ .implicit_transactions = value }, .end = words.position };
    }
    if (wire.equal(name, "cursor_close_on_commit")) {
        const value = onOff(&words) orelse return null;
        return .{ .action = .{ .cursor_close_on_commit = value }, .end = words.position };
    }
    if (wire.equal(name, "textsize")) {
        // -1: unlimited; 0: the server's default, 4096 bytes.
        if (words.take("-")) {
            if (!words.take("1")) return null;
            return .{ .action = .{ .text_size = 0x7fffffff }, .end = words.position };
        }
        const value = numberOf(words.next()) orelse return null;
        if (value > 0x7fffffff) return null;
        return .{ .action = .{ .text_size = if (value == 0) 4096 else @as(usize, @intCast(value)) }, .end = words.position };
    }
    if (wire.equal(name, "lock_timeout")) {
        if (words.take("-")) {
            if (!words.take("1")) return null;
            return .{ .action = .{ .lock_timeout = null }, .end = words.position };
        }
        const value = numberOf(words.next()) orelse return null;
        if (value > 0x7fffffff) return null;
        return .{ .action = .{ .lock_timeout = @intCast(value) }, .end = words.position };
    }
    if (wire.equal(name, "rowcount") or wire.equal(name, "query_governor_cost_limit")) {
        const value = numberOf(words.next()) orelse return null;
        return outcome(value == 0, "RAMSQL supports only 0 for this SET option; use TOP to limit rows", &words);
    }
    if (wire.equal(name, "datefirst")) {
        const value = numberOf(words.next()) orelse return null;
        return outcome(value == 7, "RAMSQL supports only SET DATEFIRST 7", &words);
    }
    if (wire.equal(name, "dateformat")) {
        const value = words.next();
        const order: DateOrder = if (wire.equal(value, "mdy")) .mdy else if (wire.equal(value, "dmy")) .dmy else if (wire.equal(value, "ymd")) .ymd else return null;
        return .{ .action = .{ .date_order = order }, .end = words.position };
    }
    if (wire.equal(name, "deadlock_priority")) {
        const normal = words.take("normal") or words.take("0");
        if (!normal) _ = words.next();
        return outcome(normal, "RAMSQL supports only SET DEADLOCK_PRIORITY NORMAL", &words);
    }
    if (wire.equal(name, "language")) {
        // us_english, 'us_english' or N'us_english'
        _ = words.take("n");
        const quoted = words.take("'");
        const value = words.next();
        if (quoted and !words.take("'")) return null;
        return outcome(wire.equal(value, "us_english") or wire.equal(value, "english"), "RAMSQL supports only SET LANGUAGE us_english", &words);
    }
    if (wire.equal(name, "statistics")) {
        _ = words.next(); // IO, TIME, PROFILE, XML
        const value = onOff(&words) orelse return null;
        return outcome(!value, "RAMSQL does not send SET STATISTICS output; use EXPLAIN ANALYZE", &words);
    }
    if (wire.equal(name, "transaction")) {
        if (!words.take("isolation") or !words.take("level")) return null;
        const level = isolationLevel(&words) orelse return null;
        return .{ .action = .{ .isolation = level }, .end = words.position };
    }
    // SET a, b, c ON
    var conflicting = false;
    var allowed: Allowed = allowedOf(name) orelse return null;
    while (words.take(",")) {
        const other = allowedOf(words.next()) orelse return null;
        if (other == .either or other == allowed) continue;
        if (allowed == .either) allowed = other else conflicting = true;
    }
    const value = onOff(&words) orelse return null;
    const fits = !conflicting and (allowed == .either or (allowed == .on) == value);
    return outcome(fits, "RAMSQL does not support this value of the SET option", &words);
}

fn outcome(fits: bool, reason: []const u8, words: *const Words) Setting {
    return .{ .action = if (fits) Action{ .accepted = {} } else Action{ .refused = reason }, .end = words.position };
}

fn isolationLevel(words: *Words) ?Isolation {
    if (words.take("serializable")) return .serializable;
    if (words.take("snapshot")) return .snapshot;
    if (words.take("repeatable")) return if (words.take("read")) .repeatable_read else null;
    if (!words.take("read")) return null;
    if (words.take("committed")) return .read_committed;
    return if (words.take("uncommitted")) .read_uncommitted else null;
}

fn allowedOf(name: []const u8) ?Allowed {
    for (flags) |flag| if (wire.equal(name, flag.name)) return flag.allowed;
    return null;
}

pub const Verb = enum { begin, commit, rollback };
pub const Control = struct { verb: Verb, end: usize };

/// `IF @@TRANCOUNT > 0 COMMIT TRAN` (ODBC and JDBC end a transaction so
/// when they do not use a transaction manager request). Null: something
/// else. `end` is past the statement.
pub fn conditionalControl(source: []const u8, start: usize) ?Control {
    var words: Words = .{ .source = source, .position = start };
    if (!words.take("if") or !words.take("@@trancount") or !words.take(">") or !words.take("0")) return null;
    const verb: Verb = if (words.take("commit")) .commit else if (words.take("rollback")) .rollback else return null;
    if (!words.take("tran") and !words.take("transaction") and !words.take("work")) return null;
    return if (boundary(&words)) .{ .verb = verb, .end = words.position } else null;
}

/// `BEGIN|COMMIT|ROLLBACK TRAN[SACTION]` without a name.
pub fn plainControl(source: []const u8, start: usize) ?Control {
    var words: Words = .{ .source = source, .position = start };
    const verb: Verb = if (words.take("begin")) .begin else if (words.take("commit")) .commit else if (words.take("rollback")) .rollback else return null;
    if (!words.take("tran") and !words.take("transaction")) return null;
    return if (boundary(&words)) .{ .verb = verb, .end = words.position } else null;
}

/// The next word starts a new statement (or nothing follows).
fn boundary(words: *const Words) bool {
    const word = words.peek();
    if (word.len == 0 or word[0] == ';') return true;
    for ([_][]const u8{ "set", "begin", "commit", "rollback", "select", "insert", "update", "delete", "if" }) |start| {
        if (wire.equal(word, start)) return true;
    }
    return false;
}

/// The end of the statement at `start`: its top-level `;`, or the text's end.
pub fn statementEnd(source: []const u8, start: usize) usize {
    var position = start;
    while (position < source.len) {
        if (source[position] == ';') return position;
        const next = wire.skipQuoted(source, position) orelse return source.len;
        position = if (next == position) position + 1 else next;
    }
    return position;
}

/// The end of a statement under SET FMTONLY ON or NO_BROWSETABLE ON.
/// Clients write `SELECT * FROM t SET FMTONLY OFF` without a semicolon
/// between them (bulk copy, SqlClient's CommandBehavior.KeyInfo).
pub fn optionEnd(source: []const u8, start: usize) usize {
    const end = statementEnd(source, start);
    var words: Words = .{ .source = source[0..end], .position = start };
    while (true) {
        const at = words.position;
        const word = words.next();
        if (word.len == 0) return end;
        if (!wire.equal(word, "set")) continue;
        var after = words;
        if ((after.take("fmtonly") or after.take("no_browsetable")) and (after.take("on") or after.take("off"))) return at;
    }
}

/// `text` without its FOR BROWSE; null: it has none.
pub fn withoutBrowse(text: []const u8) ?[]const u8 {
    const last = "browse";
    if (text.len < last.len + 4 or !wire.equal(text[text.len - last.len ..], last)) return null;
    const before = wire.trimSpace(text[0 .. text.len - last.len]);
    // At least one blank between the words, and one before FOR.
    if (before.len == text.len - last.len or before.len < 4) return null;
    const word = before.len - 3;
    if (!wire.equal(before[word..], "for") or wire.nameByte(before[word - 1])) return null;
    return wire.trimSpace(before[0..word]);
}

/// `SELECT @@TRANCOUNT` alone: the end of the statement. The session
/// counts BEGIN TRAN, not the engine.
pub fn transactionCount(source: []const u8, start: usize) ?usize {
    var words: Words = .{ .source = source, .position = start };
    if (!words.take("select") or !words.take("@@trancount")) return null;
    const word = words.peek();
    return if (word.len == 0 or word[0] == ';') words.position else null;
}

/// Past blanks, comments and empty statements.
pub fn skipEmpty(source: []const u8, start: usize) usize {
    var position = start;
    while (true) {
        position = wire.skipBlank(source, position);
        if (position == source.len or source[position] != ';') return position;
        position += 1;
    }
}

/// The batch is one unit for the engine: it uses control flow or, with
/// `variables`, a variable, whose scope crosses semicolons. The parameters
/// of an RPC are not variables: their values are spliced into each statement.
pub fn procedural(source: []const u8, variables: bool) bool {
    var position: usize = 0;
    var statement = true;
    while (position < source.len) {
        position = wire.skipBlank(source, position);
        if (position == source.len) return false;
        const byte = source[position];
        if (byte == ';') {
            statement = true;
            position += 1;
            continue;
        }
        const next = wire.skipQuoted(source, position) orelse return false;
        if (next != position) {
            position = next;
            statement = false;
            continue;
        }
        if (byte == '@') {
            // @@ROWCOUNT and the like belong to the session, not the batch.
            if (position + 1 < source.len and source[position + 1] == '@') {
                position += 2;
                continue;
            }
            if (variables) return true;
            position += 1;
            statement = false;
            continue;
        }
        if (!wire.nameByte(byte)) {
            position += 1;
            statement = false;
            continue;
        }
        const start = position;
        while (position < source.len and wire.nameByte(source[position])) position += 1;
        if (!statement) continue;
        statement = false;
        const word = source[start..position];
        for ([_][]const u8{ "declare", "if", "while", "exec", "execute", "print", "raiserror", "throw", "return", "goto", "waitfor" }) |control| {
            if (wire.equal(word, control)) return true;
        }
        var words: Words = .{ .source = source, .position = position };
        if (wire.equal(word, "begin")) {
            const after = words.peek();
            const transaction = after.len == 0 or after[0] == ';' or wire.equal(after, "tran") or wire.equal(after, "transaction") or
                wire.equal(after, "work") or wire.equal(after, "isolation") or wire.equal(after, "read");
            if (!transaction) return true;
        }
        if (wire.equal(word, "create") or wire.equal(word, "alter")) {
            if (words.take("or")) _ = words.next();
            const after = words.peek();
            for ([_][]const u8{ "proc", "procedure", "function", "trigger" }) |routine| if (wire.equal(after, routine)) return true;
        }
    }
    return false;
}

pub const Assignment = enum { set, select };

/// `SET @x = ...` or `SELECT @x = ...`: a statement whose results go to
/// parameters. Null: any other statement.
pub fn assignment(source: []const u8, start: usize) ?Assignment {
    var words: Words = .{ .source = source, .position = start };
    const verb: Assignment = if (words.take("set")) .set else if (words.take("select")) .select else return null;
    const name = words.next();
    if (name.len < 2 or name[0] != '@' or name[1] == '@') return null;
    return if (words.take("=")) verb else null;
}

pub const Use = struct { name: []const u8, end: usize };

/// `USE name` at `start`: the database (without its quotes) and the end.
pub fn useDatabase(source: []const u8, start: usize) ?Use {
    var words: Words = .{ .source = source, .position = start };
    if (!words.take("use")) return null;
    const at = wire.skipBlank(source, words.position);
    if (at == source.len) return null;
    if (source[at] == '[' or source[at] == '"') {
        const end = wire.skipQuoted(source, at) orelse return null;
        return .{ .name = source[at + 1 .. end - 1], .end = end };
    }
    const name = words.next();
    if (!wire.nameByte(name[0])) return null;
    return .{ .name = name, .end = words.position };
}

pub const Unprepare = struct { handle: i64, end: usize };

/// `EXEC sp_unprepare n` (JDBC releases its handles in one batch).
pub fn unprepareCall(source: []const u8, start: usize) ?Unprepare {
    var words: Words = .{ .source = source, .position = start };
    if (!words.take("exec") and !words.take("execute")) return null;
    if (!words.take("sp_unprepare") and !words.take("sp_cursorunprepare")) return null;
    const handle = numberOf(words.next()) orelse return null;
    return .{ .handle = @intCast(handle), .end = words.position };
}
