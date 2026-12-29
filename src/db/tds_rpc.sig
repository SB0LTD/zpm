//! RPC requests: the procedure (by number or name), its arguments, the
//! roles of the system procedures' own arguments and the declaration list
//! of a parameterized statement.
//! Source: Microsoft [MS-TDS], section 2.2.6.6; the argument lists are the
//! published ones of the sp_prepare and sp_cursor families.
const wire = @import("tds_wire.sig");
const types = @import("tds_types.sig");
const Error = wire.Error;

/// The most parameters of one statement (SQL Server's own limit).
pub const max_parameters: usize = 2100;

pub const Procedure = enum {
    executesql,
    prepare,
    execute,
    prepexec,
    unprepare,
    cursoropen,
    cursorprepare,
    cursorexecute,
    cursorprepexec,
    cursorunprepare,
    cursorfetch,
    cursoroption,
    cursorclose,
    reset_connection,
    describe_first_result_set,
    describe_undeclared_parameters,
    /// Anything else: a stored procedure of the database.
    user,
};

/// What an argument of a system procedure is.
pub const Role = enum { statement, parameters, handle, cursor, scroll, concurrency, rows, options, fetch, row, count, code, value };
pub const role_count = @as(usize, @intFromEnum(Role.value)) + 1;

fn numbered(number: u64) ?Procedure {
    return switch (number) {
        2 => .cursoropen,
        3 => .cursorprepare,
        4 => .cursorexecute,
        5 => .cursorprepexec,
        6 => .cursorunprepare,
        7 => .cursorfetch,
        8 => .cursoroption,
        9 => .cursorclose,
        10 => .executesql,
        11 => .prepare,
        12 => .execute,
        13 => .prepexec,
        15 => .unprepare,
        // 1 is sp_cursor (positioned updates), 14 is sp_prepexecrpc.
        else => null,
    };
}

fn named(name: []const u8) Procedure {
    const table = [_]struct { name: []const u8, procedure: Procedure }{
        .{ .name = "sp_executesql", .procedure = .executesql },
        .{ .name = "sp_prepare", .procedure = .prepare },
        .{ .name = "sp_execute", .procedure = .execute },
        .{ .name = "sp_prepexec", .procedure = .prepexec },
        .{ .name = "sp_unprepare", .procedure = .unprepare },
        .{ .name = "sp_cursoropen", .procedure = .cursoropen },
        .{ .name = "sp_cursorprepare", .procedure = .cursorprepare },
        .{ .name = "sp_cursorexecute", .procedure = .cursorexecute },
        .{ .name = "sp_cursorprepexec", .procedure = .cursorprepexec },
        .{ .name = "sp_cursorunprepare", .procedure = .cursorunprepare },
        .{ .name = "sp_cursorfetch", .procedure = .cursorfetch },
        .{ .name = "sp_cursoroption", .procedure = .cursoroption },
        .{ .name = "sp_cursorclose", .procedure = .cursorclose },
        .{ .name = "sp_reset_connection", .procedure = .reset_connection },
        .{ .name = "sp_describe_first_result_set", .procedure = .describe_first_result_set },
        .{ .name = "sp_describe_undeclared_parameters", .procedure = .describe_undeclared_parameters },
    };
    var bare = name;
    for ([_][]const u8{ "sys.", "[sys].", "master..", "master.sys.", "master.dbo.", "dbo." }) |prefix| {
        if (name.len > prefix.len + 3 and wire.equal(name[0..prefix.len], prefix) and wire.equal(name[prefix.len..][0..3], "sp_")) bare = name[prefix.len..];
    }
    for (table) |entry| if (wire.equal(bare, entry.name)) return entry.procedure;
    return .user;
}

const Slot = struct { name: []const u8, role: Role };

/// The procedure's own arguments in order; those after them are the
/// statement's.
pub fn slots(procedure: Procedure) []const Slot {
    return switch (procedure) {
        .executesql => &.{ .{ .name = "@stmt", .role = .statement }, .{ .name = "@params", .role = .parameters } },
        .prepare => &.{ .{ .name = "@handle", .role = .handle }, .{ .name = "@params", .role = .parameters }, .{ .name = "@stmt", .role = .statement }, .{ .name = "@options", .role = .options } },
        .execute => &.{.{ .name = "@handle", .role = .handle }},
        .prepexec => &.{ .{ .name = "@handle", .role = .handle }, .{ .name = "@params", .role = .parameters }, .{ .name = "@stmt", .role = .statement } },
        .unprepare, .cursorunprepare => &.{.{ .name = "@handle", .role = .handle }},
        .cursoropen => &.{ .{ .name = "@cursor", .role = .cursor }, .{ .name = "@stmt", .role = .statement }, .{ .name = "@scrollopt", .role = .scroll }, .{ .name = "@ccopt", .role = .concurrency }, .{ .name = "@rowcount", .role = .rows }, .{ .name = "@paramdef", .role = .parameters } },
        .cursorprepare => &.{ .{ .name = "@handle", .role = .handle }, .{ .name = "@params", .role = .parameters }, .{ .name = "@stmt", .role = .statement }, .{ .name = "@options", .role = .options }, .{ .name = "@scrollopt", .role = .scroll }, .{ .name = "@ccopt", .role = .concurrency } },
        .cursorexecute => &.{ .{ .name = "@handle", .role = .handle }, .{ .name = "@cursor", .role = .cursor }, .{ .name = "@scrollopt", .role = .scroll }, .{ .name = "@ccopt", .role = .concurrency }, .{ .name = "@rowcount", .role = .rows } },
        .cursorprepexec => &.{ .{ .name = "@handle", .role = .handle }, .{ .name = "@cursor", .role = .cursor }, .{ .name = "@params", .role = .parameters }, .{ .name = "@stmt", .role = .statement }, .{ .name = "@scrollopt", .role = .scroll }, .{ .name = "@ccopt", .role = .concurrency }, .{ .name = "@rowcount", .role = .rows } },
        .cursorfetch => &.{ .{ .name = "@cursor", .role = .cursor }, .{ .name = "@fetchtype", .role = .fetch }, .{ .name = "@rownum", .role = .row }, .{ .name = "@nrows", .role = .count } },
        .cursoroption => &.{ .{ .name = "@cursor", .role = .cursor }, .{ .name = "@code", .role = .code }, .{ .name = "@value", .role = .value } },
        .cursorclose => &.{.{ .name = "@cursor", .role = .cursor }},
        .describe_first_result_set => &.{ .{ .name = "@tsql", .role = .statement }, .{ .name = "@params", .role = .parameters }, .{ .name = "@browse_information_mode", .role = .options } },
        .describe_undeclared_parameters => &.{ .{ .name = "@tsql", .role = .statement }, .{ .name = "@params", .role = .parameters } },
        .reset_connection, .user => &.{},
    };
}

/// Whether arguments after the procedure's own are the statement's.
pub fn takesValues(procedure: Procedure) bool {
    return switch (procedure) {
        .executesql, .execute, .prepexec, .cursoropen, .cursorexecute, .cursorprepexec, .user => true,
        else => false,
    };
}

pub const Argument = struct {
    name: []const u8,
    by_reference: bool = false,
    use_default: bool = false,
    kind: types.Type = .{},
    value: types.Value = .{ .null_value = {} },
};

/// Reads the RPCs of one request in order.
pub const Reader = struct {
    cursor: wire.Cursor,
    /// Room for a value that came in several chunks: the last argument's.
    scratch: []u8,
    name: [256]u8 = undefined,
    procedure: Procedure = .user,
    procedure_name: [512]u8 = undefined,
    procedure_name_len: usize = 0,
    no_execute: bool = false,
    /// fNoMetaData: the caller has the column metadata already.
    no_metadata: bool = false,

    /// The procedure and its option flags.
    pub fn begin(self: *Reader) Error!void {
        const length = try self.cursor.number(2);
        if (length == 0xffff) {
            const number = try self.cursor.number(2);
            self.procedure = numbered(number) orelse return error.UnsupportedRpc;
            self.procedure_name_len = 0;
        } else {
            if (length == 0 or length > 128 * 4) return error.MalformedPacket;
            const name = try wire.fromUtf16(try self.cursor.take(@intCast(length * 2)), &self.procedure_name);
            self.procedure_name_len = name.len;
            self.procedure = named(name);
        }
        // fWithRecomp and fReuseMetaData are hints without effect here.
        const options = try self.cursor.number(2);
        if (options & ~@as(u64, 7) != 0) return error.MalformedPacket;
        self.no_metadata = options & 2 != 0;
    }

    pub fn procedureName(self: *const Reader) []const u8 {
        return self.procedure_name[0..self.procedure_name_len];
    }

    pub fn ended(self: *const Reader) bool {
        return self.cursor.position == self.cursor.source.len;
    }

    /// The next argument, or null at the end of this RPC (past the flag
    /// that separates it from the next one).
    pub fn next(self: *Reader) Error!?Argument {
        if (self.ended()) return null;
        const first = self.cursor.source[self.cursor.position];
        if (first == 0xff or first == 0xfe) {
            self.cursor.position += 1;
            self.no_execute = first == 0xfe;
            return null;
        }
        const units = try self.cursor.number(1);
        if (units > 128) return error.MalformedPacket;
        const name = try wire.fromUtf16(try self.cursor.take(@intCast(units * 2)), &self.name);
        const status = try self.cursor.number(1);
        if (status & 0x08 != 0) return error.UnsupportedValue; // encrypted (Always Encrypted)
        if (status & ~@as(u64, 3) != 0) return error.MalformedPacket;
        const kind = try types.readType(&self.cursor);
        if (kind.token == types.Token.table) return error.UnsupportedValue;
        const value = try types.readValue(&self.cursor, &kind, false, self.scratch);
        return .{ .name = name, .by_reference = status & 1 != 0, .use_default = status & 2 != 0, .kind = kind, .value = value };
    }

    /// Skips to the RPC after this one. False: there is none, or the rest
    /// cannot be read.
    pub fn skip(self: *Reader) bool {
        while (self.next() catch return false) |_| {}
        return !self.ended();
    }
};

/// One declared parameter of a statement. The name lies in the declaration
/// text and the literal in the session's value text.
pub const Parameter = struct {
    name_start: u32 = 0,
    name_len: u16 = 0,
    declared: types.Declared = .{},
    supplied: bool = false,
    /// Declared OUTPUT, and asked back by the caller.
    output: bool = false,
    returned: bool = false,
    /// The caller gave no name; this one is the session's.
    unnamed: bool = false,
    /// Its place among the RPC's arguments (RETURNVALUE's ParamOrdinal).
    ordinal: u16 = 0,
    /// The declared default, in the declaration text; none when empty.
    default_start: u32 = 0,
    default_len: u32 = 0,
    literal_start: u32 = 0,
    literal_len: u32 = 0,
};

/// Parses `@a int, @b nvarchar(max) = N'x' OUTPUT, ...`. The count goes to
/// `count`; names are offsets into `source`.
pub fn declarations(source: []const u8, parameters: []Parameter) Error!usize {
    var count: usize = 0;
    var position = wire.skipBlank(source, 0);
    while (position < source.len) {
        if (count == parameters.len) return error.RequestTooLarge;
        if (source[position] != '@') return error.UnsupportedRpc;
        const start = position;
        position += 1;
        while (position < source.len and (wire.nameByte(source[position]) or source[position] == '@' or source[position] == '#' or source[position] == '$' or source[position] >= 0x80)) position += 1;
        if (position == start + 1 or position - start > 128 * 4 or position == source.len or !wire.whitespace(source[position])) return error.MalformedPacket;
        const name = source[start..position];
        position = wire.skipBlank(source, position);
        // "@a AS int" is also accepted by SQL Server.
        if (wire.takeBatchWord(source[position..], "AS") != null) position += 2;
        var parameter: Parameter = .{ .name_start = @intCast(start), .name_len = @intCast(name.len) };
        parameter.declared = try types.parseDeclared(source, &position);
        position = wire.skipBlank(source, position);
        if (position < source.len and source[position] == '=') {
            position = wire.skipBlank(source, position + 1);
            const default_start = position;
            position = try defaultEnd(source, position);
            if (position == default_start) return error.MalformedPacket;
            parameter.default_start = @intCast(default_start);
            parameter.default_len = @intCast(position - default_start);
            position = wire.skipBlank(source, position);
        }
        for ([_][]const u8{ "OUTPUT", "OUT" }) |word| {
            if (wire.takeBatchWord(source[position..], word) == null) continue;
            parameter.output = true;
            position = wire.skipBlank(source, position + word.len);
            break;
        }
        if (nameIndex(source, parameters[0..count], name, count) != null) return error.MalformedPacket;
        parameters[count] = parameter;
        count += 1;
        if (position == source.len) break;
        if (source[position] != ',') return error.UnsupportedRpc;
        position = wire.skipBlank(source, position + 1);
        if (position == source.len) return error.MalformedPacket;
    }
    return count;
}

/// The end of a default: one constant, signed or in parentheses.
fn defaultEnd(source: []const u8, start: usize) Error!usize {
    var position = start;
    var depth: usize = 0;
    while (position < source.len) {
        const byte = source[position];
        if (depth == 0 and (byte == ',' or wire.whitespace(byte))) break;
        if (byte == '(') depth += 1;
        if (byte == ')') {
            if (depth == 0) break;
            depth -= 1;
        }
        const next = wire.skipQuoted(source, position) orelse return error.MalformedPacket;
        position = if (next == position) position + 1 else next;
    }
    return if (depth == 0) position else error.MalformedPacket;
}

/// The parameter called `name`. `hint`: where to look first; statements
/// use their parameters in order.
pub fn nameIndex(names: []const u8, parameters: []const Parameter, name: []const u8, hint: usize) ?usize {
    if (name.len == 0) return null;
    if (hint < parameters.len and matches(names, &parameters[hint], name)) return hint;
    for (parameters, 0..) |*parameter, index| if (matches(names, parameter, name)) return index;
    return null;
}

fn matches(names: []const u8, parameter: *const Parameter, name: []const u8) bool {
    if (parameter.name_len != name.len) return false;
    const other = names[parameter.name_start..][0..parameter.name_len];
    // Generated names (@P1 ... @P2100) differ at their end.
    return wire.lower(other[other.len - 1]) == wire.lower(name[name.len - 1]) and wire.equal(other, name);
}
