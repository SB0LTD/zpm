//! MySQL character sets, date and time packets, statement text scanning and
//! prepared-statement parameters.
//!
//! A bound parameter becomes a literal of the statement's text: the engine
//! then plans the statement with its values, as it plans any other text.
//! The rendering is deterministic, so a statement parked on a lock is
//! delivered again with the same bytes.
//!
//! Value formats: dev.mysql.com/doc/dev/mysql-server/latest/page_protocol_binary_resultset.html.
const std = @import("std");

pub const Error = error{ MalformedPacket, RequestTooLarge, InvalidDatetimeFormat, NumericValueOutOfRange, InvalidParameterValue };

// ---- character sets --------------------------------------------------------

/// Character sets a connection may use. Text is UTF-8 inside the server;
/// latin1 (MySQL's is Windows-1252) is converted on the wire.
pub const Charset = enum {
    utf8mb4,
    utf8mb3,
    latin1,
    ascii,
    binary,

    pub fn name(self: Charset) []const u8 {
        return @tagName(self);
    }
};

pub const Collation = struct { id: u16, name: []const u8, charset: Charset };

pub const binary_collation: u16 = 63;

/// The first collation of a character set is its default.
pub const collations = [_]Collation{
    .{ .id = 255, .name = "utf8mb4_0900_ai_ci", .charset = .utf8mb4 },
    .{ .id = 45, .name = "utf8mb4_general_ci", .charset = .utf8mb4 },
    .{ .id = 46, .name = "utf8mb4_bin", .charset = .utf8mb4 },
    .{ .id = 224, .name = "utf8mb4_unicode_ci", .charset = .utf8mb4 },
    .{ .id = 246, .name = "utf8mb4_unicode_520_ci", .charset = .utf8mb4 },
    .{ .id = 278, .name = "utf8mb4_0900_as_cs", .charset = .utf8mb4 },
    .{ .id = 305, .name = "utf8mb4_0900_as_ci", .charset = .utf8mb4 },
    .{ .id = 309, .name = "utf8mb4_0900_bin", .charset = .utf8mb4 },
    .{ .id = 33, .name = "utf8mb3_general_ci", .charset = .utf8mb3 },
    .{ .id = 83, .name = "utf8mb3_bin", .charset = .utf8mb3 },
    .{ .id = 192, .name = "utf8mb3_unicode_ci", .charset = .utf8mb3 },
    .{ .id = 8, .name = "latin1_swedish_ci", .charset = .latin1 },
    .{ .id = 5, .name = "latin1_german1_ci", .charset = .latin1 },
    .{ .id = 15, .name = "latin1_danish_ci", .charset = .latin1 },
    .{ .id = 31, .name = "latin1_german2_ci", .charset = .latin1 },
    .{ .id = 47, .name = "latin1_bin", .charset = .latin1 },
    .{ .id = 48, .name = "latin1_general_ci", .charset = .latin1 },
    .{ .id = 49, .name = "latin1_general_cs", .charset = .latin1 },
    .{ .id = 94, .name = "latin1_spanish_ci", .charset = .latin1 },
    .{ .id = 11, .name = "ascii_general_ci", .charset = .ascii },
    .{ .id = 65, .name = "ascii_bin", .charset = .ascii },
    .{ .id = binary_collation, .name = "binary", .charset = .binary },
};

/// The collation a handshake names. The other utf8mb4 and utf8mb3 language
/// collations differ in order only, which a connection's collation does not
/// change here: they read as their unicode_ci. 0 is no choice.
pub fn collationById(id: u16) ?*const Collation {
    const wanted: u16 = switch (id) {
        0 => 45,
        225...245, 247, 256...277, 279...304, 306...308, 310...323 => 224,
        193...215, 223, 76 => 192,
        else => id,
    };
    for (&collations) |*entry| if (entry.id == wanted) return entry;
    return null;
}

pub fn collationByName(text: []const u8) ?*const Collation {
    for (&collations) |*entry| if (std.ascii.eqlIgnoreCase(entry.name, text)) return entry;
    // MySQL's older spelling of utf8mb3 collations.
    if (text.len > 5 and std.ascii.eqlIgnoreCase(text[0..5], "utf8_")) {
        for (&collations) |*entry| if (entry.charset == .utf8mb3 and std.ascii.eqlIgnoreCase(entry.name["utf8mb3_".len..], text[5..])) return entry;
    }
    return null;
}

pub fn charsetByName(text: []const u8) ?Charset {
    if (std.ascii.eqlIgnoreCase(text, "utf8")) return .utf8mb3;
    inline for (.{ Charset.utf8mb4, Charset.utf8mb3, Charset.latin1, Charset.ascii, Charset.binary }) |charset|
        if (std.ascii.eqlIgnoreCase(text, @tagName(charset))) return charset;
    return null;
}

pub fn defaultCollation(charset: Charset) *const Collation {
    for (&collations) |*entry| if (entry.charset == charset) return entry;
    unreachable; // every character set has an entry
}

/// Windows-1252's 0x80 to 0x9f. MySQL maps its five unassigned bytes to the
/// C1 control of the same number.
const windows_1252 = [32]u16{
    0x20ac, 0x0081, 0x201a, 0x0192, 0x201e, 0x2026, 0x2020, 0x2021, 0x02c6, 0x2030, 0x0160, 0x2039, 0x0152, 0x008d, 0x017d, 0x008f,
    0x0090, 0x2018, 0x2019, 0x201c, 0x201d, 0x2022, 0x2013, 0x2014, 0x02dc, 0x2122, 0x0161, 0x203a, 0x0153, 0x009d, 0x017e, 0x0178,
};

/// The latin1 byte of the UTF-8 character at `at` ('?' when latin1 has
/// none, as MySQL converts), moving `at` past it.
pub fn nextLatin1(source: []const u8, at: *usize) u8 {
    const lead = source[at.*];
    const count: usize = if (lead < 0x80) 1 else if ((lead & 0xe0) == 0xc0) 2 else if ((lead & 0xf0) == 0xe0) 3 else if ((lead & 0xf8) == 0xf0) 4 else 1;
    if (count == 1 or count > source.len - at.*) {
        at.* += 1;
        return if (lead < 0x80) lead else '?';
    }
    var code: u32 = switch (count) {
        2 => lead & 0x1f,
        3 => lead & 0x0f,
        else => lead & 0x07,
    };
    for (source[at.* + 1 ..][0 .. count - 1]) |byte| code = (code << 6) | (byte & 0x3f);
    at.* += count;
    if (code >= 0xa0 and code <= 0xff) return @intCast(code);
    for (windows_1252, 0..) |mapped, index| if (mapped == code) return @intCast(0x80 + index);
    return '?';
}

pub fn latin1Length(source: []const u8) usize {
    var at: usize = 0;
    var count: usize = 0;
    while (at < source.len) : (count += 1) _ = nextLatin1(source, &at);
    return count;
}

/// Text of a latin1 client as UTF-8.
pub fn fromLatin1(out: *Text, source: []const u8) Error!void {
    for (source) |byte| {
        const code: u16 = if (byte >= 0x80 and byte < 0xa0) windows_1252[byte - 0x80] else byte;
        if (code < 0x80) {
            try out.byte(@intCast(code));
        } else if (code < 0x800) {
            try out.byte(@intCast(0xc0 | (code >> 6)));
            try out.byte(@intCast(0x80 | (code & 0x3f)));
        } else {
            try out.byte(@intCast(0xe0 | (code >> 12)));
            try out.byte(@intCast(0x80 | ((code >> 6) & 0x3f)));
            try out.byte(@intCast(0x80 | (code & 0x3f)));
        }
    }
}

// ---- bounded text ----------------------------------------------------------

pub const Text = struct {
    buffer: []u8,
    len: usize = 0,

    pub fn slice(self: *const Text) []const u8 {
        return self.buffer[0..self.len];
    }

    pub fn byte(self: *Text, value: u8) Error!void {
        if (self.len == self.buffer.len) return error.RequestTooLarge;
        self.buffer[self.len] = value;
        self.len += 1;
    }

    pub fn add(self: *Text, value: []const u8) Error!void {
        if (value.len > self.buffer.len - self.len) return error.RequestTooLarge;
        @memcpy(self.buffer[self.len..][0..value.len], value);
        self.len += value.len;
    }

    pub fn print(self: *Text, comptime format: []const u8, args: anytype) Error!void {
        const written = std.fmt.bufPrint(self.buffer[self.len..], format, args) catch return error.RequestTooLarge;
        self.len += written.len;
    }
};

// ---- dates and times -------------------------------------------------------

/// Days since 2000-01-01, the engine's day number, of 1970-01-01.
const unix_epoch_days = -10957;
pub const microseconds_per_day: i64 = 86400 * 1000000;

pub const Moment = struct {
    year: i64 = 0,
    month: u8 = 0,
    day: u8 = 0,
    hour: u8 = 0,
    minute: u8 = 0,
    second: u8 = 0,
    microsecond: u32 = 0,

    /// The proleptic Gregorian date of a day number since 2000-01-01.
    pub fn ofDays(days: i64) Moment {
        const z = days - unix_epoch_days + 719468;
        const era = @divFloor(z, 146097);
        const doe = z - era * 146097;
        const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
        const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
        const mp = @divFloor(5 * doy + 2, 153);
        const month = if (mp < 10) mp + 3 else mp - 9;
        return .{
            .year = yoe + era * 400 + @as(i64, if (month <= 2) 1 else 0),
            .month = @intCast(month),
            .day = @intCast(doy - @divFloor(153 * mp + 2, 5) + 1),
        };
    }

    /// The date and time of microseconds since 2000-01-01 00:00:00.
    pub fn ofMicroseconds(value: i64) Moment {
        var out = ofDays(@divFloor(value, microseconds_per_day));
        out.setTime(@intCast(@mod(value, microseconds_per_day)));
        return out;
    }

    pub fn setTime(self: *Moment, microseconds: u64) void {
        const seconds = microseconds / 1000000;
        self.hour = @intCast(seconds / 3600);
        self.minute = @intCast((seconds / 60) % 60);
        self.second = @intCast(seconds % 60);
        self.microsecond = @intCast(microseconds % 1000000);
    }

    /// MySQL's DATE and DATETIME hold the years 0 to 9999.
    pub fn representable(self: *const Moment) bool {
        return self.year >= 0 and self.year <= 9999;
    }
};

fn digits(out: []u8, value: u64) void {
    var rest = value;
    var at = out.len;
    while (at != 0) {
        at -= 1;
        out[at] = @intCast('0' + rest % 10);
        rest /= 10;
    }
}

/// `YYYY-MM-DD`.
pub fn dateText(moment: *const Moment, out: *[32]u8) []const u8 {
    digits(out[0..4], @intCast(moment.year));
    out[4] = '-';
    digits(out[5..7], moment.month);
    out[7] = '-';
    digits(out[8..10], moment.day);
    return out[0..10];
}

/// `HH:MM:SS[.ffffff]` at `out[at..]` with `decimals` fractional digits.
fn clockText(moment: *const Moment, decimals: u8, out: []u8) usize {
    digits(out[0..2], moment.hour);
    out[2] = ':';
    digits(out[3..5], moment.minute);
    out[5] = ':';
    digits(out[6..8], moment.second);
    if (decimals == 0) return 8;
    out[8] = '.';
    digits(out[9..15], moment.microsecond);
    return @as(usize, 9) + @min(decimals, 6);
}

/// `YYYY-MM-DD HH:MM:SS[.ffffff]`.
pub fn momentText(moment: *const Moment, decimals: u8, out: *[32]u8) []const u8 {
    _ = dateText(moment, out);
    out[10] = ' ';
    return out[0 .. 11 + clockText(moment, decimals, out[11..])];
}

/// `[-]HH:MM:SS[.ffffff]`; the hours of an engine TIME are at most 24.
pub fn timeText(moment: *const Moment, decimals: u8, out: *[32]u8) []const u8 {
    return out[0..clockText(moment, decimals, out)];
}

// ---- statement text --------------------------------------------------------

/// Finds the `?` placeholders and `;` separators of a statement's text,
/// outside its strings, quoted names and comments.
pub const Scanner = struct {
    source: []const u8,
    position: usize = 0,
    /// Backslashes escape in strings (sql_mode without NO_BACKSLASH_ESCAPES).
    backslash: bool = true,

    pub const Mark = struct { at: usize, kind: enum { placeholder, separator } };

    pub fn next(self: *Scanner) ?Mark {
        const source = self.source;
        while (self.position < source.len) {
            const at = self.position;
            const byte = source[at];
            switch (byte) {
                '?', ';' => {
                    self.position += 1;
                    return .{ .at = at, .kind = if (byte == '?') .placeholder else .separator };
                },
                '\'', '"', '`' => self.quoted(byte),
                '#' => self.line(),
                '-' => if (lineComment(source[at..])) self.line() else {
                    self.position += 1;
                },
                '/' => if (at + 1 < source.len and source[at + 1] == '*') self.block() else {
                    self.position += 1;
                },
                else => self.position += 1,
            }
        }
        return null;
    }

    /// Past white space and comments.
    pub fn skip(self: *Scanner) void {
        while (self.position < self.source.len) {
            const rest = self.source[self.position..];
            if (rest[0] <= ' ') {
                self.position += 1;
            } else if (rest[0] == '#' or lineComment(rest)) {
                self.line();
            } else if (rest.len > 1 and rest[0] == '/' and rest[1] == '*') {
                self.block();
            } else return;
        }
    }

    pub fn quoted(self: *Scanner, quote: u8) void {
        const source = self.source;
        self.position += 1;
        while (self.position < source.len) {
            const byte = source[self.position];
            self.position += 1;
            if (byte == '\\' and self.backslash and quote != '`') {
                self.position = @min(self.position + 1, source.len);
            } else if (byte == quote) {
                // A doubled quote is one quote of the text.
                if (self.position == source.len or source[self.position] != quote) return;
                self.position += 1;
            }
        }
    }

    fn line(self: *Scanner) void {
        while (self.position < self.source.len and self.source[self.position] != '\n') self.position += 1;
    }

    fn block(self: *Scanner) void {
        self.position += 2;
        while (self.position < self.source.len) : (self.position += 1) {
            if (self.source[self.position] == '*' and self.position + 1 < self.source.len and self.source[self.position + 1] == '/') {
                self.position += 2;
                return;
            }
        }
    }
};

/// `--` starts a comment in MySQL only before white space or the end.
fn lineComment(rest: []const u8) bool {
    return rest.len >= 2 and rest[0] == '-' and rest[1] == '-' and (rest.len == 2 or rest[2] <= ' ');
}

/// The text after leading white space and plain comments. `/*!` and `/*+`
/// comments are part of a statement.
pub fn body(source: []const u8) []const u8 {
    var scan: Scanner = .{ .source = source };
    while (scan.position < source.len) {
        const rest = source[scan.position..];
        if (rest[0] <= ' ') {
            scan.position += 1;
        } else if (rest[0] == '#' or lineComment(rest)) {
            scan.line();
        } else if (rest.len > 2 and rest[0] == '/' and rest[1] == '*' and rest[2] != '!' and rest[2] != '+') {
            scan.block();
        } else break;
    }
    return source[scan.position..];
}

/// Whether nothing but white space, comments and `;` is left.
pub fn blank(source: []const u8) bool {
    var rest = body(source);
    while (rest.len != 0 and rest[0] == ';') rest = body(rest[1..]);
    return rest.len == 0;
}

/// Whether `source` holds comments and no statement. MySQL answers those
/// with OK, and blanks alone with "Query was empty".
pub fn commentOnly(source: []const u8) bool {
    if (body(source).len != 0) return false;
    for (source) |byte| if (byte > ' ') return true;
    return false;
}

/// The first statement of `source` and where the next one starts. The body
/// of a stored program keeps its own semicolons, so CREATE of one takes the
/// rest of the text, as the client sent it.
pub const Split = struct { end: usize, next: usize };
pub fn split(source: []const u8, backslash: bool) Split {
    if (storedProgram(body(source))) return .{ .end = source.len, .next = source.len };
    var scan: Scanner = .{ .source = source, .backslash = backslash };
    while (scan.next()) |mark| if (mark.kind == .separator) return .{ .end = mark.at, .next = mark.at + 1 };
    return .{ .end = source.len, .next = source.len };
}

fn storedProgram(source: []const u8) bool {
    var words: Words = .{ .source = source };
    if (!words.is("create")) return false;
    for (0..12) |_| {
        const word = words.next();
        if (word.len == 0) return false;
        inline for (.{ "procedure", "function", "trigger", "event" }) |kind| if (std.ascii.eqlIgnoreCase(word, kind)) return true;
        inline for (.{ "table", "view", "index", "database", "schema", "user", "role", "unique", "temporary", "fulltext" }) |kind| if (std.ascii.eqlIgnoreCase(word, kind)) return false;
    }
    return false;
}

/// Splits session commands into words, quoted strings and single symbols.
pub const Words = struct {
    source: []const u8,
    position: usize = 0,

    /// The next word or symbol with its quotes; empty at the end.
    pub fn next(self: *Words) []const u8 {
        const rest = body(self.source[self.position..]);
        const start = self.source.len - rest.len;
        self.position = start;
        if (rest.len == 0) return rest;
        const first = rest[0];
        if (first == '\'' or first == '"' or first == '`') {
            var scan: Scanner = .{ .source = self.source, .position = start };
            scan.quoted(first);
            self.position = scan.position;
        } else if (wordByte(first)) {
            while (self.position < self.source.len and wordByte(self.source[self.position])) self.position += 1;
        } else self.position += 1;
        return self.source[start..self.position];
    }

    /// Takes the next word when it is `word` (any case).
    pub fn is(self: *Words, word: []const u8) bool {
        const before = self.position;
        if (std.ascii.eqlIgnoreCase(self.next(), word)) return true;
        self.position = before;
        return false;
    }

    /// Whether the statement ends here (a final `;` is allowed).
    pub fn done(self: *const Words) bool {
        return blank(self.source[self.position..]);
    }
};

fn wordByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '$' or byte >= 0x80;
}

/// A quoted word without its quotes; null when it holds an escape (no
/// session command this layer reads needs one).
pub fn unquoted(word: []const u8) ?[]const u8 {
    if (word.len < 2 or (word[0] != '\'' and word[0] != '"' and word[0] != '`')) return word;
    if (word[word.len - 1] != word[0]) return null;
    const inner = word[1 .. word.len - 1];
    if (std.mem.indexOfScalar(u8, inner, word[0]) != null or std.mem.indexOfScalar(u8, inner, '\\') != null) return null;
    return inner;
}

// ---- parameters ------------------------------------------------------------

/// Field types of the binary protocol (enum_field_types).
pub const kind_decimal: u8 = 0;
pub const kind_tiny: u8 = 1;
pub const kind_short: u8 = 2;
pub const kind_long: u8 = 3;
pub const kind_float: u8 = 4;
pub const kind_double: u8 = 5;
pub const kind_null: u8 = 6;
pub const kind_timestamp: u8 = 7;
pub const kind_longlong: u8 = 8;
pub const kind_int24: u8 = 9;
pub const kind_date: u8 = 10;
pub const kind_time: u8 = 11;
pub const kind_datetime: u8 = 12;
pub const kind_year: u8 = 13;
pub const kind_varchar: u8 = 15;
pub const kind_bit: u8 = 16;
pub const kind_json: u8 = 245;
pub const kind_newdecimal: u8 = 246;
pub const kind_enum: u8 = 247;
pub const kind_set: u8 = 248;
pub const kind_tiny_blob: u8 = 249;
pub const kind_medium_blob: u8 = 250;
pub const kind_long_blob: u8 = 251;
pub const kind_blob: u8 = 252;
pub const kind_var_string: u8 = 253;
pub const kind_string: u8 = 254;
pub const kind_geometry: u8 = 255;

/// The high byte of a parameter's type: unsigned.
pub const unsigned_type: u16 = 0x8000;

pub const Options = struct {
    /// The engine reads backslashes in strings as escapes.
    backslash: bool,
    /// Strings arrive in latin1.
    latin1: bool = false,
};

fn blobKind(kind: u8) bool {
    return kind >= kind_tiny_blob and kind <= kind_blob;
}

/// A string literal of `value`; bytes that are not text become a
/// hexadecimal literal.
pub fn stringLiteral(out: *Text, value: []const u8, kind: u8, options: Options) Error!void {
    const convert = options.latin1 and !blobKind(kind);
    if (std.mem.indexOfScalar(u8, value, 0) != null or (!convert and !std.unicode.utf8ValidateSlice(value))) {
        try out.add("X'");
        for (value) |byte| {
            try out.byte("0123456789ABCDEF"[byte >> 4]);
            try out.byte("0123456789ABCDEF"[byte & 15]);
        }
        return out.byte('\'');
    }
    try out.byte('\'');
    for (value) |byte| {
        if (byte == '\'' or (byte == '\\' and options.backslash)) try out.byte(byte);
        if (byte >= 0x80 and convert) try fromLatin1(out, &.{byte}) else try out.byte(byte);
    }
    try out.byte('\'');
}

/// A decimal parameter: digits stay a number, anything else is a string for
/// the engine to judge.
fn decimalLiteral(out: *Text, value: []const u8, options: Options) Error!void {
    var seen_digit = false;
    var seen_point = false;
    var plain = value.len != 0;
    for (value, 0..) |byte, index| switch (byte) {
        '0'...'9' => seen_digit = true,
        '.' => {
            if (seen_point) plain = false;
            seen_point = true;
        },
        '-', '+' => if (index != 0) {
            plain = false;
        },
        else => plain = false,
    };
    if (plain and seen_digit) return out.add(value);
    try stringLiteral(out, value, kind_newdecimal, options);
}

fn little(source: []const u8) u64 {
    var value: u64 = 0;
    for (source, 0..) |byte, index| value |= @as(u64, byte) << @intCast(index * 8);
    return value;
}

fn takeBytes(source: []const u8, position: *usize, count: usize) Error![]const u8 {
    if (count > source.len - position.*) return error.MalformedPacket;
    const out = source[position.*..][0..count];
    position.* += count;
    return out;
}

fn takeString(source: []const u8, position: *usize) Error![]const u8 {
    const first = (try takeBytes(source, position, 1))[0];
    const size: u64 = if (first < 0xfb) first else switch (first) {
        0xfc => little(try takeBytes(source, position, 2)),
        0xfd => little(try takeBytes(source, position, 3)),
        0xfe => little(try takeBytes(source, position, 8)),
        else => return error.MalformedPacket,
    };
    if (size > source.len - position.*) return error.MalformedPacket;
    return takeBytes(source, position, @intCast(size));
}

fn integerLiteral(out: *Text, bytes: []const u8, unsigned: bool) Error!void {
    const raw = little(bytes);
    if (unsigned) return out.print("{d}", .{raw});
    const shift: u6 = @intCast(64 - bytes.len * 8);
    const value = @as(i64, @bitCast(raw << shift)) >> shift;
    try out.print("{d}", .{value});
}

/// Appends the literal of one parameter of `kind` whose value starts at
/// `position` of an execute packet.
pub fn parameter(out: *Text, kind: u8, unsigned: bool, source: []const u8, position: *usize, options: Options) Error!void {
    switch (kind) {
        kind_null => try out.add("NULL"),
        kind_tiny => try integerLiteral(out, try takeBytes(source, position, 1), unsigned),
        kind_short, kind_year => try integerLiteral(out, try takeBytes(source, position, 2), unsigned),
        kind_long, kind_int24 => try integerLiteral(out, try takeBytes(source, position, 4), unsigned),
        kind_longlong => try integerLiteral(out, try takeBytes(source, position, 8), unsigned),
        kind_float => {
            const value: f32 = @bitCast(@as(u32, @intCast(little(try takeBytes(source, position, 4)))));
            if (!std.math.isFinite(value)) return error.NumericValueOutOfRange;
            try out.print("{e}", .{value});
        },
        kind_double => {
            const value: f64 = @bitCast(little(try takeBytes(source, position, 8)));
            if (!std.math.isFinite(value)) return error.NumericValueOutOfRange;
            try out.print("{e}", .{value});
        },
        kind_date, kind_datetime, kind_timestamp => try dateParameter(out, kind == kind_date, source, position),
        kind_time => try timeParameter(out, source, position),
        kind_decimal, kind_newdecimal => try decimalLiteral(out, try takeString(source, position), options),
        kind_varchar, kind_bit, kind_json, kind_enum, kind_set, kind_tiny_blob, kind_medium_blob, kind_long_blob, kind_blob, kind_var_string, kind_string, kind_geometry => try stringLiteral(out, try takeString(source, position), kind, options),
        else => return error.InvalidParameterValue,
    }
}

fn dateParameter(out: *Text, date_only: bool, source: []const u8, position: *usize) Error!void {
    const size = (try takeBytes(source, position, 1))[0];
    if (size != 0 and size != 4 and size != 7 and size != 11) return error.MalformedPacket;
    const bytes = try takeBytes(source, position, size);
    var moment: Moment = .{};
    if (size >= 4) {
        moment.year = @intCast(little(bytes[0..2]));
        moment.month = bytes[2];
        moment.day = bytes[3];
    }
    if (size >= 7) {
        moment.hour = bytes[4];
        moment.minute = bytes[5];
        moment.second = bytes[6];
    }
    if (size == 11) moment.microsecond = @intCast(little(bytes[7..11]));
    if (!moment.representable() or moment.month > 12 or moment.day > 31 or moment.hour > 23 or moment.minute > 59 or moment.second > 59 or moment.microsecond > 999999)
        return error.InvalidDatetimeFormat;
    var buffer: [32]u8 = undefined;
    try out.byte('\'');
    try out.add(if (date_only and size <= 4) dateText(&moment, &buffer) else momentText(&moment, if (moment.microsecond == 0) 0 else 6, &buffer));
    try out.byte('\'');
}

fn timeParameter(out: *Text, source: []const u8, position: *usize) Error!void {
    const size = (try takeBytes(source, position, 1))[0];
    if (size != 0 and size != 8 and size != 12) return error.MalformedPacket;
    const bytes = try takeBytes(source, position, size);
    if (size == 0) return out.add("'00:00:00'");
    const hours = little(bytes[1..5]) * 24 + bytes[5];
    const microsecond: u64 = if (size == 12) little(bytes[8..12]) else 0;
    if (bytes[5] > 23 or bytes[6] > 59 or bytes[7] > 59 or microsecond > 999999) return error.InvalidDatetimeFormat;
    try out.byte('\'');
    if (bytes[0] != 0) try out.byte('-');
    var clock: [6]u8 = undefined;
    digits(clock[0..2], bytes[6]);
    clock[2] = ':';
    digits(clock[3..5], bytes[7]);
    if (hours < 10) try out.byte('0');
    try out.print("{d}:", .{hours});
    try out.add(clock[0..5]);
    if (microsecond != 0) {
        var fraction: [6]u8 = undefined;
        digits(&fraction, microsecond);
        try out.byte('.');
        try out.add(&fraction);
    }
    try out.byte('\'');
}
