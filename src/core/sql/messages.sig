//! Client messages (B11 wave 6, messages lane): the diagnostics record of
//! the running statement's error and the notices a statement raises, as
//! PostgreSQL's ErrorResponse / NoticeResponse fields (primary message,
//! DETAIL, HINT, statement position, CONTEXT and the schema, table,
//! column, datatype and constraint names).
//!
//! Engine errors stay payload-free Sig error values. A raise site that
//! knows what PostgreSQL reports fills the record in the same line it
//! returns the error:
//!
//!     return self.raiseWith(error.TableExists).message("relation \"{s}\" already exists", .{name}).raise();
//!
//! The wire codec uses the record only when it describes the error that
//! reached it; other errors keep their fixed texts. Everything is bounded:
//! a field that does not fit is cut at a UTF-8 boundary (a diagnostic is
//! never a reason to fail a statement). See docs/SQL_MESSAGES.md.
const std = @import("std");
const types = @import("types.sig");
const lexer = @import("lexer.sig");

const Error = types.Error;

/// ErrorResponse / NoticeResponse text fields the engine fills.
pub const Field = enum(u4) {
    message,
    detail,
    hint,
    /// CONTEXT (W): routine and SQL statement frames, innermost first.
    context,
    schema,
    table,
    column,
    datatype,
    constraint,
    /// The internal query (q) an internal position (p) points into.
    internal_query,
};

pub const field_count = 10;

/// Notice severities a statement raises (PostgreSQL's elevels below ERROR).
pub const Level = enum(u8) { debug, log, info, notice, warning };

const Span = struct { start: u16 = 0, len: u16 = 0 };

/// One diagnostics record. `bytes` is the owner's storage (the Database's
/// Config.message_bytes); with none set every write is dropped.
pub const Report = struct {
    /// The record describes `err` (set by `begin`, cleared by `reset`).
    active: bool = false,
    err: Error = error.Syntax,
    /// SQLSTATE override (RAISE ... USING ERRCODE, a condition whose
    /// engine error maps to another state); none: the error's own.
    state: [5]u8 = "00000".*,
    has_state: bool = false,
    /// Byte offset into the client's statement text + 1 (0: none). The
    /// codec turns it into PostgreSQL's 1-based character position.
    position: u32 = 0,
    /// Character position (1-based) into `internal_query` (0: none).
    internal_position: u32 = 0,
    /// Positions name the client's statement only while it is the one
    /// being bound (nested routine statements bind their own text).
    positions: bool = true,
    /// Namespace OID of the `table` field when the raiser could not name
    /// the schema itself (the Database fills `schema` from it).
    namespace: u32 = 0,
    used: u16 = 0,
    spans: [field_count]Span = @splat(.{}),
    bytes: []u8 = &.{},
    /// The owner's scratch for a value's text output (at least the
    /// value formatter's format_bytes; empty: values are not described).
    scratch: []u8 = &.{},

    pub fn reset(self: *Report) void {
        self.active = false;
        self.has_state = false;
        self.position = 0;
        self.internal_position = 0;
        self.namespace = 0;
        self.used = 0;
        self.spans = @splat(.{});
    }

    /// Start describing `err` (any earlier description is dropped).
    pub fn begin(self: *Report, err: Error) Builder {
        self.reset();
        self.active = true;
        self.err = err;
        return .{ .report = self, .err = err };
    }

    /// Add fields to the description of `err` when it is the one recorded
    /// (a caller naming the table of an error a callee described).
    pub fn amend(self: *Report, err: Error) Builder {
        return .{ .report = if (self.active and self.err == err) self else null, .err = err };
    }

    /// Whether the record describes `err` (its primary message may be
    /// empty: the error's fixed text then applies, with these fields).
    pub fn describes(self: *const Report, err: anyerror) bool {
        return self.active and @as(anyerror, self.err) == err;
    }

    pub fn text(self: *const Report, field: Field) []const u8 {
        const span = self.spans[@intFromEnum(field)];
        return self.bytes[span.start..][0..span.len];
    }

    pub fn sqlstate(self: *const Report) ?[]const u8 {
        return if (self.has_state) &self.state else null;
    }

    /// Replace `field` with `value` (cut to what is free).
    pub fn put(self: *Report, field: Field, value: []const u8) void {
        const start = self.used;
        const free = self.bytes.len - @min(self.bytes.len, start);
        const length = utf8Prefix(value, @min(free, std.math.maxInt(u16) - @as(usize, start)));
        @memcpy(self.bytes[start..][0..length], value[0..length]);
        self.used += @intCast(length);
        self.spans[@intFromEnum(field)] = .{ .start = start, .len = @intCast(length) };
    }

    /// Replace `field` with the formatted text (cut to what is free).
    pub fn print(self: *Report, field: Field, comptime format: []const u8, args: anytype) void {
        const start = self.used;
        const limit = @min(self.bytes.len, std.math.maxInt(u16));
        if (start > limit) return;
        var writer: std.Io.Writer = .fixed(self.bytes[start..limit]);
        writer.print(format, args) catch {};
        const length = utf8Complete(self.bytes[start..][0..writer.end]);
        self.used += @intCast(length);
        self.spans[@intFromEnum(field)] = .{ .start = start, .len = @intCast(length) };
    }

    /// Append the formatted text to `field` (see `append`).
    pub fn appendPrint(self: *Report, field: Field, comptime format: []const u8, args: anytype) void {
        const span = &self.spans[@intFromEnum(field)];
        if (span.len == 0 or span.start + span.len != self.used) return self.print(field, format, args);
        const limit = @min(self.bytes.len, std.math.maxInt(u16));
        if (self.used > limit) return;
        var writer: std.Io.Writer = .fixed(self.bytes[self.used..limit]);
        writer.print(format, args) catch {};
        const length = utf8Complete(self.bytes[self.used..][0..writer.end]);
        self.used += @intCast(length);
        span.len += @intCast(length);
    }

    /// Append to the end of `field`, which must be the last one written.
    pub fn append(self: *Report, field: Field, value: []const u8) void {
        const span = &self.spans[@intFromEnum(field)];
        if (span.len == 0 or span.start + span.len != self.used) return self.put(field, value);
        const free = self.bytes.len - @min(self.bytes.len, self.used);
        const length = utf8Prefix(value, @min(free, std.math.maxInt(u16) - @as(usize, self.used)));
        @memcpy(self.bytes[self.used..][0..length], value[0..length]);
        self.used += @intCast(length);
        span.len += @intCast(length);
    }

    /// Statement position of `offset` bytes into `source` (the statement
    /// text the engine runs; the codec maps it onto the client's text).
    pub fn at(self: *Report, offset: usize) void {
        if (!self.positions) return;
        self.position = @intCast(@min(offset, std.math.maxInt(u32) - 1) + 1);
    }
};

/// Chainable field writes for one raise site; a null report drops them.
pub const Builder = struct {
    report: ?*Report,
    err: Error,

    pub fn message(self: Builder, comptime format: []const u8, args: anytype) Builder {
        if (self.report) |report| report.print(.message, format, args);
        return self;
    }

    pub fn detail(self: Builder, comptime format: []const u8, args: anytype) Builder {
        if (self.report) |report| report.print(.detail, format, args);
        return self;
    }

    pub fn hint(self: Builder, comptime format: []const u8, args: anytype) Builder {
        if (self.report) |report| report.print(.hint, format, args);
        return self;
    }

    /// A text field given as bytes (no formatting).
    pub fn field(self: Builder, which: Field, value: []const u8) Builder {
        if (self.report) |report| report.put(which, value);
        return self;
    }

    pub fn schema(self: Builder, name: []const u8) Builder {
        return self.field(.schema, name);
    }

    pub fn table(self: Builder, name: []const u8) Builder {
        return self.field(.table, name);
    }

    pub fn column(self: Builder, name: []const u8) Builder {
        return self.field(.column, name);
    }

    pub fn datatype(self: Builder, name: []const u8) Builder {
        return self.field(.datatype, name);
    }

    pub fn constraint(self: Builder, name: []const u8) Builder {
        return self.field(.constraint, name);
    }

    /// Statement position: `offset` bytes into the statement text.
    pub fn position(self: Builder, offset: usize) Builder {
        if (self.report) |report| report.at(offset);
        return self;
    }

    /// SQLSTATE other than the error's own.
    pub fn state(self: Builder, code: *const [5]u8) Builder {
        if (self.report) |report| {
            report.state = code.*;
            report.has_state = true;
        }
        return self;
    }

    pub fn raise(self: Builder) Error {
        return self.err;
    }
};

/// Whether a type's input function reports a bad input as PostgreSQL's
/// `invalid input syntax for type T: "x"` / `value "x" is out of range
/// for type T` (containers, JSON and XML report their own messages).
pub fn scalarInput(ty: types.Type) bool {
    return switch (ty) {
        .int2, .int4, .int8, .oid, .xid, .numeric, .float4, .float8, .boolean, .uuid, .date, .time, .timetz,
        .timestamp, .timestamptz, .interval, .money, .inet, .cidr, .macaddr, .macaddr8, .bytea, .pg_lsn, .xid8 => true,
        else => false,
    };
}

/// The input function's message for `input` rejected by type `ty`
/// (int4in, numeric_in, float8in, date_in ...); other errors and types
/// are left undescribed.
pub noinline fn describeInput(report: *Report, err: Error, ty: types.Type, input: []const u8) void {
    if (!scalarInput(ty)) return;
    const name = types.sqlTypeName(types.dataTypeOf(ty));
    switch (err) {
        error.InvalidTextRepresentation, error.InvalidDatetimeFormat => _ = report.begin(err).message("invalid input syntax for type {s}: \"{s}\"", .{ name, input }),
        error.DatetimeFieldOverflow => _ = report.begin(err).message("date/time field value out of range: \"{s}\"", .{input}),
        error.IntegerOverflow, error.NumericValueOutOfRange => {
            if (ty == .float4 or ty == .float8) {
                _ = report.begin(err).message("\"{s}\" is out of range for type {s}", .{ input, name });
            } else _ = report.begin(err).message("value \"{s}\" is out of range for type {s}", .{ input, name });
        },
        else => {},
    }
}

/// The longest prefix of `bytes` of at most `limit` bytes that ends on a
/// UTF-8 character boundary.
pub fn utf8Prefix(bytes: []const u8, limit: usize) usize {
    if (bytes.len <= limit) return bytes.len;
    var end = limit;
    while (end > 0 and (bytes[end] & 0xc0) == 0x80) end -= 1;
    return end;
}

/// The longest prefix of `bytes` that does not end inside a UTF-8
/// character (a formatted text cut at a buffer's end).
pub fn utf8Complete(bytes: []const u8) usize {
    var start = bytes.len;
    var back: usize = 0;
    while (start > 0 and back < 4) {
        start -= 1;
        back += 1;
        if ((bytes[start] & 0xc0) != 0x80) break;
    }
    if (start == bytes.len) return bytes.len;
    const lead = bytes[start];
    const width: usize = if (lead < 0x80) 1 else if (lead >= 0xf0) 4 else if (lead >= 0xe0) 3 else if (lead >= 0xc0) 2 else 1;
    return if (bytes.len - start >= width) bytes.len else start;
}

/// PostgreSQL's 1-based character position of byte `offset` in `text`.
pub fn characterPosition(text: []const u8, offset: usize) usize {
    var count: usize = 1;
    for (text[0..@min(offset, text.len)]) |byte| {
        if ((byte & 0xc0) != 0x80) count += 1;
    }
    return count;
}

/// varstr_levenshtein (insert, delete and substitute cost 1) of two names
/// of at most 63 bytes; longer ones are `limit` + 1 (no suggestion).
pub fn levenshtein(a: []const u8, b: []const u8, limit: usize) usize {
    if (a.len > 63 or b.len > 63) return limit + 1;
    var previous: [64]u8 = undefined;
    var row: [64]u8 = undefined;
    for (0..b.len + 1) |j| previous[j] = @intCast(j);
    for (a, 0..) |byte, i| {
        row[0] = @intCast(i + 1);
        for (b, 0..) |other, j| {
            const substitute = previous[j] + @intFromBool(byte != other);
            row[j + 1] = @min(substitute, @min(previous[j + 1], row[j]) + 1);
        }
        @memcpy(previous[0 .. b.len + 1], row[0 .. b.len + 1]);
    }
    return previous[b.len];
}

/// quote_identifier: lower-case letters, digits and underscores, not
/// starting with a digit and not a reserved word, stay bare.
pub fn identifierSafe(name: []const u8) bool {
    if (name.len == 0 or types.digit(name[0])) return false;
    for (name) |byte| {
        if (!((byte >= 'a' and byte <= 'z') or types.digit(byte) or byte == '_')) return false;
    }
    return !lexer.reserved(lexer.classify(name));
}

/// Formats a name as quote_identifier does (`{f}` in a format string).
pub const Ident = struct {
    name: []const u8,

    pub fn format(self: Ident, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (identifierSafe(self.name)) return writer.writeAll(self.name);
        try writer.writeByte('"');
        for (self.name) |byte| {
            if (byte == '"') try writer.writeByte('"');
            try writer.writeByte(byte);
        }
        try writer.writeByte('"');
    }
};

pub fn ident(name: []const u8) Ident {
    return .{ .name = name };
}

/// One notice the engine raises (a view of the raiser's storage; the
/// receiver copies what it keeps).
pub const Notice = struct {
    level: Level = .notice,
    state: [5]u8 = "00000".*,
    message: []const u8 = "",
    detail: []const u8 = "",
    hint: []const u8 = "",
    context: []const u8 = "",
    /// Raised while the statement was parsed (before a query's rows are
    /// described: PostgreSQL sends it ahead of RowDescription).
    parse_time: bool = false,
};

/// Notices a statement's binding decided on (IF [NOT] EXISTS skips), sent
/// when the statement runs: at most `entries`, with `capacity` bytes of
/// text in all; more are dropped.
pub fn Pending(comptime entries: usize, comptime capacity: usize) type {
    return struct {
        const Self = @This();
        const Item = struct { state: [5]u8, start: usize, len: usize };
        count: usize = 0,
        used: usize = 0,
        items: [entries]Item = undefined,
        bytes: [capacity]u8 = undefined,

        pub fn clear(self: *Self) void {
            self.count = 0;
            self.used = 0;
        }

        pub fn add(self: *Self, state: *const [5]u8, comptime format: []const u8, args: anytype) void {
            if (self.count == entries or self.used == capacity) return;
            var writer: std.Io.Writer = .fixed(self.bytes[self.used..]);
            writer.print(format, args) catch {};
            const length = utf8Complete(self.bytes[self.used..][0..writer.end]);
            self.items[self.count] = .{ .state = state.*, .start = self.used, .len = length };
            self.used += length;
            self.count += 1;
        }

        pub fn text(self: *const Self, index: usize) []const u8 {
            const item = &self.items[index];
            return self.bytes[item.start..][0..item.len];
        }
    };
}
