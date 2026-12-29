//! Bulk load: the INSERT BULK statement and the BulkLoadBCP stream
//! (COLMETADATA, ROW and NBCROW tokens, DONE).
//!
//! INSERT BULK becomes `COPY table (columns) FROM STDIN`, the engine's
//! fast insert path; each row's values become COPY text fields. Options
//! after WITH are hints about locking and batching (TABLOCK,
//! ROWS_PER_BATCH, ORDER, CHECK_CONSTRAINTS, FIRE_TRIGGERS): RAMSQL always
//! checks constraints and fires triggers. KEEP_NULLS is how COPY behaves;
//! see docs for what differs without it.
//! Source: Microsoft [MS-TDS], sections 2.2.1.5 and 2.2.6.1.
const wire = @import("tds_wire.sig");
const types = @import("tds_types.sig");
const Error = wire.Error;

pub const max_columns: usize = 1024;

/// Whether a statement is INSERT BULK.
pub fn isInsertBulk(source: []const u8) bool {
    const rest = wire.takeBatchWord(wire.trimSpace(source), "INSERT") orelse return false;
    return wire.takeBatchWord(rest, "BULK") != null;
}

/// The next identifier, bare, [bracketed] or "quoted", appended as a
/// "quoted" PostgreSQL identifier. `fold` lower-cases it, for a name that
/// was created bare.
fn appendIdentifier(source: []const u8, position: *usize, target: []u8, used: *usize, fold: bool) Error!void {
    position.* = wire.skipBlank(source, position.*);
    if (position.* == source.len) return error.MalformedPacket;
    try wire.append(target, used, "\"");
    const first = source[position.*];
    if (first == '[' or first == '"') {
        const quote: u8 = if (first == '[') ']' else '"';
        const end = wire.skipQuoted(source, position.*) orelse return error.MalformedPacket;
        var at = position.* + 1;
        while (at < end - 1) : (at += 1) {
            const byte = source[at];
            if (byte == quote) at += 1; // doubled inside the name
            if (byte == '"') try wire.append(target, used, "\"");
            try wire.append(target, used, &.{if (fold) wire.lower(byte) else byte});
        }
        position.* = end;
    } else {
        const start = position.*;
        while (position.* < source.len) : (position.* += 1) {
            const byte = source[position.*];
            if (!wire.nameByte(byte) and byte < 0x80 and byte != '#' and byte != '$' and byte != '@') break;
            try wire.append(target, used, &.{if (fold) wire.lower(byte) else byte});
        }
        if (position.* == start) return error.MalformedPacket;
    }
    try wire.append(target, used, "\"");
}

pub const Target = struct {
    /// `"schema"."table"`, without a database name or the dbo schema.
    table: []const u8,
    /// `"a","b"`
    columns: []const u8,
};

/// Reads `INSERT BULK name (column type ..., ...) [WITH (...)]`.
pub fn parse(source: []const u8, fold: bool, target: []u8) Error!Target {
    const trimmed = wire.trimSpace(source);
    const rest = wire.takeBatchWord(trimmed, "INSERT") orelse return error.MalformedPacket;
    const body = wire.takeBatchWord(rest, "BULK") orelse return error.MalformedPacket;
    var position: usize = 0;
    var used: usize = 0;
    const table = try tableName(body, &position, fold, target, &used);
    if (position == body.len or body[position] != '(') return error.MalformedPacket;
    position += 1;
    const columns_start = used;
    while (true) {
        if (used != columns_start) try wire.append(target, &used, ",");
        try appendIdentifier(body, &position, target, &used, fold);
        // The type, with its own parentheses and collation.
        var depth: usize = 0;
        while (true) {
            position = wire.skipBlank(body, position);
            if (position == body.len) return error.MalformedPacket;
            const byte = body[position];
            if (depth == 0 and (byte == ',' or byte == ')')) break;
            if (byte == '(') depth += 1;
            if (byte == ')') depth -= 1;
            const after = wire.skipQuoted(body, position) orelse return error.MalformedPacket;
            position = if (after == position) position + 1 else after;
        }
        position += 1;
        if (body[position - 1] == ')') break;
    }
    return .{ .table = table, .columns = target[columns_start..used] };
}

/// The table name at `position` as `"schema"."table"`, without a database
/// name or the dbo schema, in `target`; `position` moves to what follows.
pub fn tableName(body: []const u8, at: *usize, fold: bool, target: []u8, written: *usize) Error![]const u8 {
    var position = at.*;
    var used = written.*;
    var parts: [4]struct { start: usize, end: usize } = undefined;
    var count: usize = 0;
    while (true) {
        if (count == parts.len) return error.MalformedPacket;
        const start = used;
        position = wire.skipBlank(body, position);
        // master..t: an empty schema is the default one.
        if (position < body.len and body[position] == '.') {
            parts[count] = .{ .start = start, .end = start };
        } else {
            try appendIdentifier(body, &position, target, &used, fold);
            parts[count] = .{ .start = start, .end = used };
        }
        count += 1;
        position = wire.skipBlank(body, position);
        if (position == body.len or body[position] != '.') break;
        position += 1;
    }
    const last = parts[count - 1];
    if (last.start == last.end) return error.MalformedPacket;
    var table = target[last.start..last.end];
    if (count > 1) {
        const schema = target[parts[count - 2].start..parts[count - 2].end];
        if (schema.len != 0 and !wire.equal(schema, "\"dbo\"")) {
            const start = used;
            // `schema` and `table` lie before `used`: appending does not move them.
            try wire.append(target, &used, schema);
            try wire.append(target, &used, ".");
            try wire.append(target, &used, table);
            table = target[start..used];
        }
    }
    at.* = position;
    written.* = used;
    return table;
}

/// The stream's columns.
pub const Columns = struct {
    kinds: [max_columns]types.Type = undefined,
    count: usize = 0,

    pub fn read(self: *Columns, cursor: *wire.Cursor) Error!void {
        if (try cursor.number(1) != 0x81) return error.MalformedPacket;
        const count: usize = @intCast(try cursor.number(2));
        if (count == 0 or count == 0xffff) return error.MalformedPacket;
        if (count > max_columns) return error.RequestTooLarge;
        for (self.kinds[0..count]) |*kind| {
            _ = try cursor.take(6); // user type, flags
            kind.* = try types.readType(cursor);
            if (kind.token == types.Token.text or kind.token == types.Token.ntext or kind.token == types.Token.image) {
                const parts: usize = @intCast(try cursor.number(1));
                for (0..parts) |_| _ = try cursor.take(@intCast(try cursor.number(2) * 2));
            }
            _ = try cursor.take(@intCast(try cursor.number(1) * 2)); // name
        }
        self.count = count;
    }
};

pub const Token = enum { row, done };

/// Reads one ROW or NBCROW into text `fields` (rendered in `text`), or the
/// closing DONE. MalformedPacket on a stream cut short: the owner reads on
/// when more packets follow.
pub fn next(columns: *const Columns, cursor: *wire.Cursor, fields: []?[]const u8, text: []u8, scratch: []u8) Error!Token {
    const token = try cursor.number(1);
    if (token == 0xfd) {
        _ = try cursor.take(4 + 4);
        // SqlBulkCopy ends with the row count of TDS 7.1 and older, 4 bytes.
        _ = try cursor.take(@min(4, cursor.source.len - cursor.position));
        return .done;
    }
    if (token != 0xd1 and token != 0xd2) return error.InvalidSequence;
    const bitmap: []const u8 = if (token == 0xd2) try cursor.take((columns.count + 7) / 8) else "";
    var used: usize = 0;
    for (columns.kinds[0..columns.count], fields[0..columns.count], 0..) |*kind, *field, index| {
        field.* = null;
        if (bitmap.len != 0 and (bitmap[index / 8] >> @intCast(index % 8)) & 1 != 0) continue;
        const value = try types.readValue(cursor, kind, true, scratch);
        if (value == .null_value) continue;
        const start = used;
        try types.appendText(text, &used, value, false);
        field.* = text[start..used];
    }
    return .row;
}
