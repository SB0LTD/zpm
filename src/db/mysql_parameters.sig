//! Which column every `?` of a statement is stored into or compared with,
//! read from its text. MySQL describes a parameter as that column; Connector/J
//! sends a BigInteger as unsigned only when it was described so.
const std = @import("std");
const V = @import("mysql_values.sig");

/// Parameters described at most; the ones after them have no column.
pub const limit = 128;

/// `query` in `out` selects the columns; `column[n]` is parameter n's place
/// in it (`none`: no column).
pub const Columns = struct {
    pub const none: u16 = 0xffff;
    query: []const u8 = "",
    column: [limit]u16 = @splat(none),
};

const Kind = enum { end, name, mark, comparison, open, close, comma, other };
const Token = struct { kind: Kind = .end, start: usize = 0, end: usize = 0 };

const Reader = struct {
    source: []const u8,
    scan: V.Scanner,

    fn next(self: *Reader) Token {
        const source = self.source;
        self.scan.skip();
        const start = self.scan.position;
        if (start == source.len) return .{ .start = start, .end = start };
        const byte = source[start];
        var kind: Kind = .other;
        if (byte == '`' or word(byte)) {
            // Its qualifiers are part of a name.
            kind = .name;
            while (true) {
                const at = self.scan.position;
                if (at < source.len and source[at] == '`') self.scan.quoted('`') else while (self.scan.position < source.len and word(source[self.scan.position])) self.scan.position += 1;
                const dot = self.scan.position;
                if (dot + 1 >= source.len or source[dot] != '.' or !(source[dot + 1] == '`' or word(source[dot + 1]))) break;
                self.scan.position += 1;
            }
        } else if (byte == '\'' or byte == '"') {
            self.scan.quoted(byte);
        } else if (std.mem.indexOfScalar(u8, "=<>!", byte) != null) {
            kind = .comparison;
            while (self.scan.position < source.len and std.mem.indexOfScalar(u8, "=<>!", source[self.scan.position]) != null) self.scan.position += 1;
        } else {
            self.scan.position += 1;
            kind = switch (byte) {
                '?' => .mark,
                '(' => .open,
                ')' => .close,
                ',' => .comma,
                else => .other,
            };
        }
        return .{ .kind = kind, .start = start, .end = self.scan.position };
    }

    fn is(self: *const Reader, token: Token, text: []const u8) bool {
        return token.kind == .name and std.ascii.eqlIgnoreCase(self.source[token.start..token.end], text);
    }

    fn any(self: *const Reader, token: Token, texts: []const []const u8) bool {
        for (texts) |text| if (self.is(token, text)) return true;
        return false;
    }
};

fn word(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '$' or byte >= 0x80;
}

/// Writes the query into `out`. No query: the statement compares no
/// parameter with a column, or its shape is not one of the simple ones.
pub fn columns(source: []const u8, backslash: bool, out: *V.Text, found: *Columns) V.Error!void {
    var reader: Reader = .{ .source = source, .scan = .{ .source = source, .backslash = backslash } };
    const verb = reader.next();
    const insert = reader.any(verb, &.{ "INSERT", "REPLACE" });
    const update = reader.is(verb, "UPDATE");
    if (!insert and !update and !reader.any(verb, &.{ "SELECT", "DELETE" })) return;
    // The tables, then where the rest begins.
    var tables: [2]usize = undefined;
    if (insert) {
        var token = reader.next();
        while (reader.any(token, &.{ "LOW_PRIORITY", "DELAYED", "HIGH_PRIORITY", "IGNORE", "INTO" })) token = reader.next();
        if (token.kind != .name) return;
        tables = .{ token.start, token.end };
    } else {
        const from = if (update) verb else (find(&reader, &.{"FROM"}) orelse return);
        const end = find(&reader, if (update) &.{"SET"} else &.{ "WHERE", "GROUP", "HAVING", "ORDER", "LIMIT", "FOR", "UNION", "WINDOW" });
        tables = .{ from.end, if (end) |token| token.start else source.len };
        var marks: V.Scanner = .{ .source = source[tables[0]..tables[1]], .backslash = backslash };
        if (marks.next() != null) return;
        reader.scan.position = verb.end;
    }
    try out.add("SELECT ");
    var count: u16 = 0;
    // INSERT's own list, else the table's columns in order.
    var listed: u16 = 0;
    var every = false;
    if (insert) {
        const at = reader.scan.position;
        const first = reader.next();
        if (first.kind == .open) {
            while (true) {
                const token = reader.next();
                if (token.kind != .name) return;
                if (count != 0) try out.add(",");
                try out.add(source[token.start..token.end]);
                count += 1;
                const after = reader.next();
                if (after.kind == .close) break;
                if (after.kind != .comma or count == Columns.none - 1) return;
            }
            listed = count;
        } else {
            reader.scan.position = at;
            every = !reader.is(first, "SET");
            if (every) try out.add("*");
        }
    }
    var parameter: usize = 0;
    var any = false;
    var depth: usize = 0;
    var values = false;
    var item: u16 = 0;
    var before: Token = .{};
    var last: Token = .{};
    while (parameter < limit) {
        const token = reader.next();
        switch (token.kind) {
            .end => break,
            .open => {
                depth += 1;
                if (depth == 1) item = 0;
            },
            .close => depth -|= 1,
            .comma => {
                if (depth == 1) item +|= 1;
            },
            .name => if (insert and depth == 0) {
                if (reader.any(token, &.{ "VALUES", "VALUE" })) values = true;
                if (reader.any(token, &.{ "ON", "SELECT", "SET", "AS" })) values = false;
            },
            .mark => {
                if (values and depth == 1 and (last.kind == .open or last.kind == .comma)) {
                    const at = reader.scan.position;
                    const after = reader.next().kind;
                    reader.scan.position = at;
                    if ((after == .comma or after == .close) and (every or item < listed)) {
                        found.column[parameter] = item;
                        any = true;
                    }
                } else if (last.kind == .comparison and before.kind == .name and !every) {
                    if (count != 0) try out.add(",");
                    try out.add(source[before.start..before.end]);
                    found.column[parameter] = count;
                    count += 1;
                    any = true;
                }
                parameter += 1;
            },
            else => {},
        }
        before = last;
        last = token;
    }
    if (!any) return;
    try out.add(" FROM ");
    try out.add(source[tables[0]..tables[1]]);
    found.query = out.slice();
}

/// The first of `words` outside parentheses.
fn find(reader: *Reader, words: []const []const u8) ?Token {
    var depth: usize = 0;
    while (true) {
        const token = reader.next();
        switch (token.kind) {
            .end => return null,
            .open => depth += 1,
            .close => depth -|= 1,
            .name => if (depth == 0 and reader.any(token, words)) return token,
            else => {},
        }
    }
}
