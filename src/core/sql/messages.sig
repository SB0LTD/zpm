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
const temporal = @import("temporal.sig");
const time_of_day = @import("time_of_day.sig");
const network = @import("network.sig");
const array_input = @import("array_input.sig");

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
    /// A position in nested text (byte offset + 1; 0: none) and the
    /// address of the text being bound: the routine context turns it into
    /// the internal position and query (_SPI_error_callback).
    nested_position: u32 = 0,
    nested_base: usize = 0,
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
        self.nested_position = 0;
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
        if (!self.positions) {
            self.nested_position = @intCast(@min(offset, std.math.maxInt(u32) - 1) + 1);
            return;
        }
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
        .timestamp, .timestamptz, .interval, .money, .inet, .cidr, .macaddr, .macaddr8, .bytea, .pg_lsn, .xid8, .tid => true,
        .pg_snapshot, .txid_snapshot => true,
        .point, .lseg, .line, .box, .path, .polygon, .circle => true,
        else => false,
    };
}

/// The input function's message for `input` rejected by type `ty`
/// (int4in, numeric_in, float8in, date_in ...); other errors and types
/// are left undescribed.
pub noinline fn describeInput(report: *Report, err: Error, ty: types.Type, input: []const u8) void {
    if (types.elementType(ty)) |element| return describeArrayInput(report, err, element, input);
    // jsonpath_in describes its own failures (value.sig jsonpathFailure).
    if (ty == .jsonpath and report.describes(err)) return;
    if (describeOwnInput(report, err, ty, input)) return;
    if (!scalarInput(ty)) return;
    // Date/time input describes its own failures (DateTimeParseError:
    // the DateStyle hint, zone and range messages) as it raises them.
    switch (ty) {
        .date, .time, .timetz, .timestamp, .timestamptz => if (report.describes(err)) return,
        else => {},
    }
    const name = inputTypeName(ty);
    // interval_in's DateTimeParseError: a field beyond its range names the
    // input; a result beyond the interval range does not.
    if (ty == .interval) switch (err) {
        error.IntervalFieldOverflow => {
            _ = report.begin(err).message("interval field value out of range: \"{s}\"", .{input});
            return;
        },
        error.DatetimeFieldOverflow => {
            _ = report.begin(err).message("interval out of range", .{});
            return;
        },
        else => {},
    };
    switch (err) {
        error.InvalidTextRepresentation, error.InvalidDatetimeFormat => _ = report.begin(err).message("invalid input syntax for type {s}: \"{s}\"", .{ name, input }),
        error.DatetimeFieldOverflow => {
            // date_in / timestamp_in: fields that decode but leave the
            // type's range.
            if (ty == .date and temporal.decodesOutOfRange(input, .date)) {
                _ = report.begin(err).message("date out of range: \"{s}\"", .{input});
                return;
            }
            if ((ty == .timestamp or ty == .timestamptz) and temporal.decodesOutOfRange(input, .timestamp)) {
                _ = report.begin(err).message("timestamp out of range: \"{s}\"", .{input});
                return;
            }
            _ = report.begin(err).message("date/time field value out of range: \"{s}\"", .{input});
            if ((ty == .date or ty == .timestamp or ty == .timestamptz) and temporal.monthDayFieldOverflow(input))
                report.print(.hint, "Perhaps you need a different \"DateStyle\" setting.", .{});
        },
        error.IntegerOverflow, error.NumericValueOutOfRange => {
            if (ty == .float4 or ty == .float8) {
                _ = report.begin(err).message("\"{s}\" is out of range for type {s}", .{ input, name });
            } else if (ty == .numeric) {
                // numeric_in: the weight or scale leaves NUMERIC's range.
                _ = report.begin(err).message("value overflows numeric format", .{});
            } else _ = report.begin(err).message("value \"{s}\" is out of range for type {s}", .{ input, name });
        },
        else => {},
    }
}

/// The type name an input function puts in its messages: the datetime
/// types name themselves shortly (date_in's "date", time_in's "time",
/// timestamp_in's "timestamp"), the rest as format_type prints them.
pub fn inputTypeName(ty: types.Type) []const u8 {
    return switch (ty) {
        .time => "time",
        .timestamp => "timestamp",
        // txid_snapshot_in is pg_snapshot_in (txid.c's names are aliases).
        .txid_snapshot => "pg_snapshot",
        else => types.sqlTypeName(types.dataTypeOf(ty)),
    };
}

/// The input function's own message where PostgreSQL's is not the
/// generic one: bit_in's digit, byteain's hex data, cidr_in's mask,
/// line_in's coefficients, the geometric types' float8in, tsvector_in /
/// tsquery_in's syntax, jsonb_in's numeric overflow and the datetime
/// types' zone names. Whether it described `err`.
fn describeOwnInput(report: *Report, err: Error, ty: types.Type, input: []const u8) bool {
    switch (ty) {
        .bit, .varbit => if (err == error.InvalidTextRepresentation) {
            // bit_in: an optional b/B (binary) or x/X (hex) prefix.
            const hex = input.len > 0 and (input[0] == 'x' or input[0] == 'X');
            const start: usize = if (input.len > 0 and (hex or input[0] == 'b' or input[0] == 'B')) 1 else 0;
            for (input[start..], start..) |byte, at| {
                const valid = if (hex) std.ascii.isHex(byte) else byte == '0' or byte == '1';
                if (valid) continue;
                const length = @min(input.len - at, utf8Length(byte));
                _ = report.begin(err).message("\"{s}\" is not a valid {s} digit", .{ input[at..][0..length], if (hex) "hexadecimal" else "binary" });
                return true;
            }
        },
        .bytea => {
            // byteain: hex format (hex_decode_safe, 22023) or escape
            // format (22P02, no input in the message).
            if (input.len >= 2 and input[0] == '\\' and input[1] == 'x') {
                var at: usize = 2;
                while (at < input.len) {
                    const byte = input[at];
                    if (byte == ' ' or byte == '\n' or byte == '\t' or byte == '\r') {
                        at += 1;
                        continue;
                    }
                    if (!std.ascii.isHex(byte)) return hexDigitMessage(report, err, input[at..]);
                    at += 1;
                    if (at >= input.len) {
                        _ = report.begin(err).message("invalid hexadecimal data: odd number of digits", .{});
                        return true;
                    }
                    if (!std.ascii.isHex(input[at])) return hexDigitMessage(report, err, input[at..]);
                    at += 1;
                }
            } else if (err == error.InvalidTextRepresentation) {
                _ = report.begin(err).message("invalid input syntax for type bytea", .{});
                return true;
            }
        },
        .cidr => if (err == error.InvalidTextRepresentation) {
            // cidr_in: an address that parses as inet has bits right of
            // its mask.
            _ = network.parse(input, false) catch return false;
            _ = report.begin(err).message("invalid cidr value: \"{s}\"", .{input});
            report.print(.detail, "Value has bits set to right of mask.", .{});
            return true;
        },
        .point, .lseg, .line, .box, .path, .polygon, .circle => switch (err) {
            error.NumericValueOutOfRange, error.IntegerOverflow => {
                // float8in_internal on the coordinate that overflows.
                var tokens = std.mem.tokenizeAny(u8, input, " \t\n\r\x0b\x0c,()[]{}<>");
                while (tokens.next()) |token| {
                    const value = std.fmt.parseFloat(f64, token) catch continue;
                    // A spelled-out infinity is in range.
                    if (!std.math.isInf(value) or std.mem.indexOfAny(u8, token, "iI") != null) continue;
                    _ = report.begin(err).message("\"{s}\" is out of range for type double precision", .{token});
                    return true;
                }
            },
            error.InvalidTextRepresentation => if (ty == .line) {
                // line_in: {A,B,C} with A = B = 0, or two equal points.
                var numbers: [5]f64 = undefined;
                var count: usize = 0;
                var tokens = std.mem.tokenizeAny(u8, input, " \t\n\r\x0b\x0c,()[]{}");
                while (tokens.next()) |token| {
                    if (count == numbers.len) return false;
                    numbers[count] = std.fmt.parseFloat(f64, token) catch return false;
                    count += 1;
                }
                // A well-formed {A,B,C} (line_decode accepted it).
                const trimmed = std.mem.trim(u8, input, " \t\n\r\x0b\x0c");
                const braced = std.mem.indexOfScalar(u8, input, '{') != null;
                if (braced and trimmed.len > 0 and trimmed[0] == '{' and trimmed[trimmed.len - 1] == '}' and count == 3 and numbers[0] == 0 and numbers[1] == 0) {
                    _ = report.begin(err).message("invalid line specification: A and B cannot both be zero", .{});
                    return true;
                }
                if (!braced and count == 4 and numbers[0] == numbers[2] and numbers[1] == numbers[3]) {
                    _ = report.begin(err).message("invalid line specification: must be two distinct points", .{});
                    return true;
                }
            },
            else => {},
        },
        .tsvector => if (err == error.Syntax) {
            _ = report.begin(err).message("syntax error in tsvector: \"{s}\"", .{input});
            return true;
        },
        .tsquery => switch (err) {
            error.Syntax => {
                _ = report.begin(err).message("syntax error in tsquery: \"{s}\"", .{input});
                return true;
            },
            error.InvalidParameterValue => {
                _ = report.begin(err).message("distance in phrase operator must be an integer value between zero and 16384 inclusive", .{});
                return true;
            },
            else => {},
        },
        .jsonb => if (err == error.NumericValueOutOfRange) {
            _ = report.begin(err).message("value overflows numeric format", .{});
            return true;
        },
        .date, .time, .timetz, .timestamp, .timestamptz => if (err == error.InvalidParameterValue) {
            // DecodeDateTime / DecodeTimeOnly's DTERR_BAD_TIMEZONE: the
            // zone name as the parser downcased it.
            const name = if (ty == .time or ty == .timetz)
                (if (time_of_day.parse(input)) |parsed| parsed.named else |_| null)
            else
                temporal.zoneNameOf(input);
            const zone = name orelse return false;
            var lowered: [64]u8 = undefined;
            const length = @min(zone.len, lowered.len);
            for (zone[0..length], 0..) |byte, index| lowered[index] = std.ascii.toLower(byte);
            _ = report.begin(err).message("time zone \"{s}\" not recognized", .{lowered[0..length]});
            return true;
        },
        else => {},
    }
    return false;
}

fn hexDigitMessage(report: *Report, err: Error, rest: []const u8) bool {
    const length = @min(rest.len, utf8Length(rest[0]));
    _ = report.begin(err).message("invalid hexadecimal digit: \"{s}\"", .{rest[0..length]});
    return true;
}

/// The byte length of the UTF-8 character `lead` starts (pg_mblen).
fn utf8Length(lead: u8) usize {
    if (lead < 0x80) return 1;
    if (lead >= 0xf0) return 4;
    if (lead >= 0xe0) return 3;
    if (lead >= 0xc0) return 2;
    return 1;
}

/// A typmod coercion's message for a value of type `ty` the typmod
/// `typmod` rejects (varchar / bpchar / bit / varbit lengths, numeric
/// precision and scale); `bits` is a bit string's length.
pub noinline fn describeTypmod(report: *Report, err: Error, ty: types.Type, typmod: i32, bits: usize) void {
    switch (err) {
        error.StringDataRightTruncation => switch (ty) {
            .varchar => _ = report.begin(err).message("value too long for type character varying({d})", .{typmod - 4}),
            .bpchar => _ = report.begin(err).message("value too long for type character({d})", .{typmod - 4}),
            .varbit => _ = report.begin(err).message("bit string too long for type bit varying({d})", .{typmod}),
            else => {},
        },
        error.StringDataLengthMismatch => if (ty == .bit) {
            _ = report.begin(err).message("bit string length {d} does not match type bit({d})", .{ bits, typmod });
        },
        error.NumericValueOutOfRange, error.IntegerOverflow => if (ty == .numeric and typmod >= 4) {
            _ = report.begin(err).message("numeric field overflow", .{});
            numericFieldDetail(report, typmod);
        },
        else => {},
    }
}

/// apply_typmod's DETAIL for NUMERIC(p,s) (typmod + 4; s is an 11-bit
/// signed field): "less than 10^(p-s)", or 1 when p equals s.
pub fn numericFieldDetail(report: *Report, typmod: i32) void {
    const raw = typmod - 4;
    const precision: i32 = (raw >> 16) & 0xffff;
    const scale: i32 = ((raw & 0x7ff) ^ 1024) - 1024;
    const digits = precision - scale;
    if (digits != 0) {
        report.print(.detail, "A field with precision {d}, scale {d} must round to an absolute value less than 10^{d}.", .{ precision, scale, digits });
    } else report.print(.detail, "A field with precision {d}, scale {d} must round to an absolute value less than 1.", .{ precision, scale });
}

/// apply_typmod's refusal of an infinite value for NUMERIC(p,s).
pub fn numericInfiniteOverflow(report: *Report, err: Error, typmod: i32) void {
    const raw = typmod - 4;
    const precision: i32 = (raw >> 16) & 0xffff;
    const scale: i32 = ((raw & 0x7ff) ^ 1024) - 1024;
    _ = report.begin(err).message("numeric field overflow", .{});
    report.print(.detail, "A field with precision {d}, scale {d} cannot hold an infinite value.", .{ precision, scale });
}

/// pg_input_error_info's OUT parameters (all text).
pub const input_error_fields = [_][]const u8{ "message", "detail", "hint", "sql_error_code" };

/// SQLSTATEs of the errors a type's input function, its typmod coercion
/// and a domain's checks report softly (pg_input_is_valid /
/// pg_input_error_info, PostgreSQL's ereturn into an ErrorSaveContext):
/// data exceptions (class 22), integrity constraint violations (23) and
/// the name lookups and syntax errors of input functions. Other errors
/// (capacity, cancel, unsupported) stay hard: null. An unknown type name
/// fails while the call binds, before any input runs.
const soft_states = [_]struct { []const u8, *const [5]u8 }{
    .{ "InvalidTextRepresentation", "22P02" },        .{ "NumericValueOutOfRange", "22003" },
    .{ "IntegerOverflow", "22003" },                  .{ "InvalidDatetimeFormat", "22007" },
    .{ "DatetimeFieldOverflow", "22008" },            .{ "IntervalFieldOverflow", "22015" },
    .{ "InvalidTimeZoneDisplacement", "22009" },      .{ "StringDataRightTruncation", "22001" },
    .{ "StringDataLengthMismatch", "22026" },         .{ "InvalidParameterValue", "22023" },
    .{ "InvalidBinaryRepresentation", "22P03" },      .{ "CharacterNotInRepertoire", "22021" },
    .{ "UntranslatableCharacter", "22P05" },          .{ "InvalidEscapeSequence", "22025" },
    .{ "DivisionByZero", "22012" },                   .{ "NullValueNotAllowed", "22004" },
    .{ "DataException", "22000" },                    .{ "ArraySubscriptError", "2202E" },
    .{ "InvalidXmlContent", "2200N" },                .{ "InvalidXmlDocument", "2200M" },
    .{ "NotAnXmlDocument", "2200L" },                 .{ "InvalidXmlComment", "2200S" },
    .{ "InvalidXmlProcessingInstruction", "2200T" },  .{ "InvalidRegularExpression", "2201B" },
    .{ "SubstringError", "22011" },                   .{ "ErrorInAssignment", "22005" },
    .{ "ZeroLengthCharacterString", "2200F" },        .{ "DuplicateJsonObjectKeyValue", "22030" },
    .{ "InvalidArgumentForPowerFunction", "2201F" },
    .{ "NotNullViolation", "23502" },                 .{ "CheckViolation", "23514" },
    // Input functions that look names up (regclass, regtype, regproc ...)
    // or parse a language (jsonpath, tsquery) report these softly too.
    .{ "Syntax", "42601" },                           .{ "UndefinedObject", "42704" },
    .{ "UndefinedFunction", "42883" },                .{ "AmbiguousFunction", "42725" },
    .{ "TableNotFound", "42P01" },                    .{ "UndefinedSchema", "3F000" },
};

/// The SQLSTATE of `err` when an input check reports it softly.
pub fn softInputState(err: anyerror) ?*const [5]u8 {
    const name = @errorName(err);
    for (soft_states) |entry| if (std.mem.eql(u8, entry[0], name)) return entry[1];
    return null;
}

/// The message of a soft input error no raise site described: the
/// input function's generic text for `type_name`.
pub fn softInputMessage(report: *Report, err: anyerror, type_name: []const u8, input: []const u8) void {
    const name = @errorName(err);
    if (std.mem.eql(u8, name, "IntegerOverflow")) return report.print(.message, "integer out of range", .{});
    if (std.mem.eql(u8, name, "DivisionByZero")) return report.print(.message, "division by zero", .{});
    if (std.mem.eql(u8, name, "NumericValueOutOfRange")) return report.print(.message, "value \"{s}\" is out of range for type {s}", .{ input, type_name });
    if (std.mem.eql(u8, name, "DatetimeFieldOverflow")) return report.print(.message, "date/time field value out of range: \"{s}\"", .{input});
    report.print(.message, "invalid input syntax for type {s}: \"{s}\"", .{ type_name, input });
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
    /// Statement position + 1 (0: none; scan.l's warnings).
    position: u32 = 0,
    /// Raised once the statement's rows were produced (its AFTER
    /// triggers): COPY (query) TO sends it after the data.
    after_rows: bool = false,
    /// A position (1-based, in characters) into the text of an internal
    /// query (0: none), as an error's.
    internal_position: u32 = 0,
    internal_query: []const u8 = "",
};


/// Notices a statement's binding decided on (IF [NOT] EXISTS skips), sent
/// when the statement runs: at most `entries`, with `capacity` bytes of
/// text in all; more are dropped.
pub fn Pending(comptime entries: usize, comptime capacity: usize) type {
    return struct {
        const Self = @This();
        const Item = struct { state: [5]u8, start: usize, len: usize, detail_len: usize = 0, group: u16 = 0 };
        count: usize = 0,
        /// The group new notices join (an ALTER TABLE action's position:
        /// a recursion's notices can be sent action by action).
        group: u16 = 0,
        used: usize = 0,
        items: [entries]Item = undefined,
        bytes: [capacity]u8 = undefined,

        pub fn clear(self: *Self) void {
            self.count = 0;
            self.used = 0;
            self.group = 0;
        }

        /// Orders the notices by group, keeping each group's order.
        pub fn sortByGroup(self: *Self) void {
            var at: usize = 1;
            while (at < self.count) : (at += 1) {
                const item = self.items[at];
                var to = at;
                while (to > 0 and self.items[to - 1].group > item.group) : (to -= 1) self.items[to] = self.items[to - 1];
                self.items[to] = item;
            }
        }

        pub fn add(self: *Self, state: *const [5]u8, comptime format: []const u8, args: anytype) void {
            if (self.count == entries or self.used == capacity) return;
            var writer: std.Io.Writer = .fixed(self.bytes[self.used..]);
            writer.print(format, args) catch {};
            const length = utf8Complete(self.bytes[self.used..][0..writer.end]);
            self.items[self.count] = .{ .state = state.*, .start = self.used, .len = length, .group = self.group };
            self.used += length;
            self.count += 1;
        }

        /// As `add`, with a DETAIL line.
        pub fn addDetail(self: *Self, state: *const [5]u8, comptime format: []const u8, args: anytype, detail_text: []const u8) void {
            const before = self.count;
            self.add(state, format, args);
            if (self.count == before) return;
            const room = self.bytes.len - self.used;
            const length = utf8Complete(detail_text[0..@min(detail_text.len, room)]);
            @memcpy(self.bytes[self.used..][0..length], detail_text[0..length]);
            self.items[self.count - 1].detail_len = length;
            self.used += length;
        }

        pub fn text(self: *const Self, index: usize) []const u8 {
            const item = &self.items[index];
            return self.bytes[item.start..][0..item.len];
        }

        pub fn detailText(self: *const Self, index: usize) []const u8 {
            const item = &self.items[index];
            return self.bytes[item.start + item.len ..][0..item.detail_len];
        }
    };
}

/// array_in's message for a rejected array literal: an element's own
/// failure stands; otherwise the structural one (array_input.sig).
noinline fn describeArrayInput(report: *Report, err: Error, element: types.Type, input: []const u8) void {
    if (report.describes(err)) return;
    switch (array_input.check(input, if (element == .box) ';' else ',')) {
        .none => {},
        .malformed => |detail| _ = report.begin(err).message("malformed array literal: \"{s}\"", .{input}).detail("{s}", .{detail}),
        .bounds => |bound| _ = switch (bound) {
            .lower_above_upper => report.begin(err).message("upper bound cannot be less than lower bound", .{}),
            .upper_too_large => |upper| report.begin(err).message("array upper bound is too large: {d}", .{upper}),
            .out_of_range => report.begin(err).message("array bound is out of integer range", .{}),
            .too_many_dims => report.begin(err).message("number of array dimensions exceeds the maximum allowed ({d})", .{array_input.max_dims}),
            .size_too_large => report.begin(err).message("array size exceeds the maximum allowed (134217727)", .{}),
        },
    }
}
