//! The batch SqlBulkCopy (System.Data.SqlClient, Microsoft.Data.SqlClient)
//! sends before a load, and sp_tablecollations_100.
//!
//! It asks for three result sets: @@TRANCOUNT, the target's columns
//! (SET FMTONLY ON) and their collations. The older drivers and, without
//! catalog discovery, the newest name the columns with SELECT *; those
//! batches are ordinary statements here. Drivers from version 7 on first
//! collect the column names from sys.all_columns in a variable and run the
//! SELECT as dynamic SQL, for the sake of hidden columns. RAMSQL has no
//! hidden columns, so the variable would hold every column in order, which
//! is what SELECT * is: `begin` writes that statement in its place. It does
//! so only for a batch that does nothing else.
const wire = @import("tds_wire.sig");

/// The next token from `position`: a word, a quoted name or string, or one
/// symbol. Empty at the end.
fn next(source: []const u8, position: *usize) []const u8 {
    position.* = wire.skipBlank(source, position.*);
    const start = position.*;
    if (start == source.len) return "";
    const quoted = wire.skipQuoted(source, start) orelse source.len;
    if (quoted != start) {
        position.* = quoted;
        return source[start..quoted];
    }
    while (position.* < source.len and (wire.nameByte(source[position.*]) or source[position.*] == '@')) position.* += 1;
    if (position.* == start) position.* += 1;
    return source[start..position.*];
}

/// Consumes `words` in order. False: something else comes.
fn takeAll(source: []const u8, position: *usize, comptime words: []const []const u8) bool {
    var at = position.*;
    for (words) |word| if (!wire.equal(next(source, &at), word)) return false;
    position.* = at;
    return true;
}

fn skipEnds(source: []const u8, position: *usize) void {
    while (takeAll(source, position, &.{";"})) {}
}

pub const Collations = struct {
    /// The table's name as the string literal spells it, quotes doubled.
    name: []const u8,
    end: usize,
};

/// `EXEC [db]..sp_tablecollations_100 N'[schema].[table]'` at `start`.
pub fn collationsCall(source: []const u8, start: usize) ?Collations {
    var at = start;
    const verb = next(source, &at);
    if (!wire.equal(verb, "exec") and !wire.equal(verb, "execute")) return null;
    var name: []const u8 = "";
    for (0..8) |_| {
        const before = at;
        const token = next(source, &at);
        if (token.len == 0) return null;
        if (token[0] == '.') {
            name = "";
        } else if (name.len == 0) {
            name = token;
        } else {
            at = before;
            break;
        }
    }
    if (name.len > 2 and (name[0] == '[' or name[0] == '"')) name = name[1 .. name.len - 1];
    if (!wire.equal(name, "sp_tablecollations_100") and !wire.equal(name, "sp_tablecollations_90")) return null;
    var literal = next(source, &at);
    if (wire.equal(literal, "n")) literal = next(source, &at);
    if (literal.len < 3 or literal[0] != '\'' or literal[literal.len - 1] != '\'') return null;
    return .{ .name = literal[1 .. literal.len - 1], .end = at };
}

/// Whether `query[0..length]` is such a batch, which then consists of
/// statements the session runs one by one. A batch that builds its SELECT
/// is written anew in place (it gets shorter).
pub fn begin(query: []u8, length: *usize) bool {
    const source = query[0..length.*];
    var at: usize = 0;
    if (!takeAll(source, &at, &.{ "select", "@@trancount" })) return false;
    skipEnds(source, &at);
    const middle = at;
    // The first SET FMTONLY ON ends what the batch prepares.
    var on = middle;
    while (true) {
        on = at;
        if (takeAll(source, &at, &.{ "set", "fmtonly", "on" })) break;
        if (next(source, &at).len == 0) return false;
    }
    skipEnds(source, &at);
    const select = at;
    var tail: usize = undefined;
    var table: []const u8 = "";
    if (takeAll(source, &at, &.{ "exec", "(", "n", "'SELECT '", "+", "@column_names", "+", "n" })) {
        const literal = next(source, &at);
        const prefix = "' FROM ";
        if (literal.len < prefix.len + 2 or !wire.equal(literal[0..prefix.len], prefix) or literal[literal.len - 1] != '\'') return false;
        table = literal[prefix.len .. literal.len - 1];
        if (!takeAll(source, &at, &.{")"})) return false;
        skipEnds(source, &at);
        if (!collectsNames(source[middle..on], table)) return false;
    } else if (on == middle and takeAll(source, &at, &.{ "select", "*", "from" })) {
        while (true) {
            tail = at;
            if (takeAll(source, &at, &.{ "set", "fmtonly", "off" })) break;
            if (next(source, &at).len == 0) return false;
        }
        at = tail;
    } else return false;
    if (!takeAll(source, &at, &.{ "set", "fmtonly", "off" })) return false;
    skipEnds(source, &at);
    tail = at;
    const call = collationsCall(source, at) orelse return false;
    at = call.end;
    skipEnds(source, &at);
    if (wire.skipBlank(source, at) != source.len) return false;
    if (table.len == 0) return true;

    // Every part moves towards the start, so a forward copy is safe; the
    // checks above put the table's name well behind these words.
    const head = "SELECT @@TRANCOUNT; SET FMTONLY ON; SELECT * FROM ";
    const between = "; SET FMTONLY OFF; ";
    if (select < head.len + between.len) return false;
    var used: usize = head.len;
    @memcpy(query[0..used], head);
    var from: usize = @intFromPtr(table.ptr) - @intFromPtr(query.ptr);
    const table_end = from + table.len;
    while (from < table_end) : (from += 1) {
        query[used] = query[from];
        used += 1;
        // A quote is doubled inside the literal.
        if (query[from] == '\'') from += 1;
    }
    @memcpy(query[used..][0..between.len], between);
    used += between.len;
    for (tail..length.*) |index| {
        query[used] = query[index];
        used += 1;
    }
    length.* = used;
    return true;
}

/// Whether `source` only collects the names of `table`'s columns in
/// @Column_Names: it declares the variable, reads all_columns for the
/// OBJECT_ID of the same table, and has no statement with an effect.
fn collectsNames(source: []const u8, table: []const u8) bool {
    var at: usize = 0;
    var declares = false;
    var reads = false;
    var names = false;
    while (true) {
        const token = next(source, &at);
        if (token.len == 0) return declares and reads and names;
        inline for (.{ "insert", "update", "delete", "merge", "create", "alter", "drop", "truncate", "grant", "revoke", "deny", "print", "raiserror", "throw", "waitfor", "commit", "rollback", "tran", "transaction", "use" }) |word| {
            if (wire.equal(token, word)) return false;
        }
        if (wire.equal(token, "declare")) {
            declares = declares or takeAll(source, &at, &.{ "@column_names", "nvarchar" });
        } else if (wire.equal(token, "exec") or wire.equal(token, "execute")) {
            // Only the query the batch built from its own constants.
            if (!takeAll(source, &at, &.{ "sp_executesql", "@column_name_query", "," })) return false;
        } else if (wire.equal(token, "all_columns") or wire.equal(token, "[all_columns]")) {
            reads = true;
        } else if (wire.equal(token, "object_id")) {
            if (!takeAll(source, &at, &.{"("})) continue;
            const literal = next(source, &at);
            if (literal.len < 2 or literal[0] != '\'') continue;
            const name = literal[1 .. literal.len - 1];
            // The catalog's own columns are looked at too.
            if (wire.equal(name, table)) names = true;
        }
    }
}
