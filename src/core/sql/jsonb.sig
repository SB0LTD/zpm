//! JSON / JSONB values (Layer 0, Q04). Deliberately separate from
//! src/core/json.sig (a non-validating key finder): this file implements
//! PostgreSQL's input validation, canonical JSONB form and operators.
//!
//! JSON keeps the validated input text verbatim. JSONB is a canonical binary
//! held in a text cell: object keys ordered by (length, bytes) with duplicate
//! keys last-wins, numbers as NUMERIC, nesting depth up to Config.json_depth
//! (deeper is 54001), encoded size up to Config.text_bytes (54000). Input must
//! be RFC 8259 JSON with PostgreSQL's escape rules: surrogate pairs combine,
//! a lone surrogate or bad text is 22P02 and `\u0000` is 22P05 for JSONB.
//! Output uses PostgreSQL's spacing (`{"a": 1, "b": [1, 2]}`). Operators:
//! -> ->> #> #>> @> <@ ?, btree ordering (PostgreSQL's compareJsonbContainers:
//! object > array > boolean > number > string > null, containers by size
//! first, a top-level scalar as a one-element pseudo array), jsonb_typeof and
//! jsonb_array_length. Strings compare bytewise (the reference compares them
//! with the database collation; ASCII-only data agrees).
//!
//! Binary format (little-endian): value = tag u8 + body;
//! 0 null, 1 false, 2 true, 3 number {special u8, negative u8, dscale u16,
//! n u8, n coefficient bytes}, 4 string {len u16, bytes}, 5 array {count u16,
//! size u16, elements}, 6 object {count u16, size u16, (key string body,
//! value)*}. `size` counts the bytes after the header.
//!
//! A number NUMERIC keeps out of line (more digits or a larger scale than
//! its inline coefficient) has n 0xff followed by its u32 byte length and
//! the coefficient's base-10^9 u32 limbs, least significant first. An inline
//! coefficient has at most 32 bytes, so older documents never contain that
//! marker and every value keeps one encoding.
//!
//! Wide forms (B12 wave 7, value-heap lane: documents over 64 KiB live out
//! of line): a string of 0xffff or more bytes has len 0xffff followed by its
//! u32 length; a container whose body exceeds 0xfffe bytes has count and
//! size 0xffff followed by count u32 and size u32. Narrow values keep their
//! bytes, so each value has exactly one encoding and older documents (at most
//! 65535 bytes in all) never contain the 0xffff markers. Object keys stay
//! u16 (a longer key is 54000).
const std = @import("std");
const types = @import("types.sig");
const numeric = @import("numeric.sig");
const stack_guard = @import("stack_guard.sig");
const Error = types.Error;

pub const Tag = enum(u8) { null_value = 0, false_value = 1, true_value = 2, number = 3, string = 4, array = 5, object = 6 };

fn get16(bytes: []const u8) usize {
    return @as(usize, bytes[0]) | (@as(usize, bytes[1]) << 8);
}

fn put16(bytes: []u8, value: usize) void {
    bytes[0] = @truncate(value);
    bytes[1] = @truncate(value >> 8);
}

fn get32(bytes: []const u8) usize {
    return get16(bytes) | (get16(bytes[2..]) << 16);
}

fn put32(bytes: []u8, value: usize) void {
    put16(bytes, value & 0xffff);
    put16(bytes[2..], (value >> 16) & 0xffff);
}

/// The 16-bit length marking a wide string or container.
const wide_mark: usize = 0xffff;

/// The coefficient byte count marking a number with out-of-line limbs.
const long_mark: u8 = 0xff;
/// Its header: the 6 bytes of any number, then the u32 limb length.
const long_header: usize = 10;

/// Largest narrow container body; longer ones use the wide header.
const narrow_size: usize = 0xfffe;

pub const StringHeader = struct { len: usize, body: usize };

/// A string's length and the offset of its bytes.
pub fn stringHeader(bytes: []const u8, at: usize) StringHeader {
    const short = get16(bytes[at + 1 ..]);
    if (short != wide_mark) return .{ .len = short, .body = at + 3 };
    return .{ .len = get32(bytes[at + 3 ..]), .body = at + 7 };
}

pub const ContainerHeader = struct { count: usize, size: usize, body: usize };

/// A container's member count, body size and body offset.
pub fn containerHeader(bytes: []const u8, at: usize) ContainerHeader {
    const size = get16(bytes[at + 3 ..]);
    if (size != wide_mark) return .{ .count = get16(bytes[at + 1 ..]), .size = size, .body = at + 5 };
    return .{ .count = get32(bytes[at + 5 ..]), .size = get32(bytes[at + 9 ..]), .body = at + 13 };
}

/// Finishes a string whose 2-byte length slot is at `slot` and whose bytes
/// run to the end of `data[0..len.*]`, widening it in place when needed.
fn closeString(data: []u8, len: *usize, slot: usize) error{TextCapacity}!void {
    const length = len.* - slot - 2;
    if (length < wide_mark) return put16(data[slot..], length);
    if (data.len - len.* < 4) return error.TextCapacity;
    const body = data[slot + 2 .. len.*];
    std.mem.copyBackwards(u8, data[slot + 6 ..][0..body.len], body);
    put16(data[slot..], wide_mark);
    put32(data[slot + 2 ..], length);
    len.* += 4;
}

/// Finishes the container whose 5-byte header is at `header`, widening it
/// in place when its body exceeds a narrow size.
fn closeContainer(data: []u8, len: *usize, header: usize, count: usize) error{TextCapacity}!void {
    const size = len.* - header - 5;
    if (size <= narrow_size) {
        put16(data[header + 1 ..], count);
        put16(data[header + 3 ..], size);
        return;
    }
    if (data.len - len.* < 8) return error.TextCapacity;
    const body = data[header + 5 .. len.*];
    std.mem.copyBackwards(u8, data[header + 13 ..][0..body.len], body);
    put16(data[header + 1 ..], wide_mark);
    put16(data[header + 3 ..], wide_mark);
    put32(data[header + 5 ..], count);
    put32(data[header + 9 ..], size);
    len.* += 8;
}

/// Total encoded size of the value starting at `at`.
pub fn sizeAt(bytes: []const u8, at: usize) usize {
    return switch (@as(Tag, @enumFromInt(bytes[at]))) {
        .null_value, .false_value, .true_value => 1,
        .number => if (bytes[at + 5] == long_mark) long_header + get32(bytes[at + 6 ..]) else 6 + @as(usize, bytes[at + 5]),
        .string => blk: {
            const header = stringHeader(bytes, at);
            break :blk header.body - at + header.len;
        },
        .array, .object => blk: {
            const header = containerHeader(bytes, at);
            break :blk header.body - at + header.size;
        },
    };
}

pub fn tagOf(bytes: []const u8) Tag {
    return @enumFromInt(bytes[0]);
}

/// Structural check of untrusted JSONB bytes (change-record replay): every
/// tag, length and count stays within bounds, numbers are well formed and
/// object keys are in canonical order without duplicates.
pub fn validBinary(bytes: []const u8, depth_limit: usize, digits: usize) bool {
    if (bytes.len == 0) return false;
    const end = validAt(bytes, 0, bytes.len, depth_limit, digits) orelse return false;
    return end == bytes.len;
}

fn validAt(bytes: []const u8, at: usize, limit: usize, depth: usize, digits: usize) ?usize {
    if (at >= limit or bytes[at] > 6) return null;
    switch (@as(Tag, @enumFromInt(bytes[at]))) {
        .null_value, .false_value, .true_value => return at + 1,
        .number => {
            if (limit - at < 6 or bytes[at + 1] > 3 or bytes[at + 2] > 1) return null;
            if (bytes[at + 5] == long_mark) return validLongAt(bytes, at, limit, digits);
            if (bytes[at + 5] > 32) return null;
            const end = at + 6 + bytes[at + 5];
            if (end > limit or get16(bytes[at + 3 ..]) > numeric.max_scale) return null;
            const value = numberAt(bytes, at);
            if (numeric.digitCount(value.coef()) > digits) return null;
            return end;
        },
        .string => {
            if (limit - at < 3) return null;
            const wide = get16(bytes[at + 1 ..]) == wide_mark;
            if (wide and limit - at < 7) return null;
            const header = stringHeader(bytes, at);
            // One encoding per value: a wide length is never narrow.
            if (wide and header.len < wide_mark) return null;
            if (header.len > limit - header.body) return null;
            return header.body + header.len;
        },
        .array, .object => {
            if (depth == 0 or limit - at < 5) return null;
            const object = bytes[at] == @intFromEnum(Tag.object);
            const wide = get16(bytes[at + 3 ..]) == wide_mark;
            if (wide and (limit - at < 13 or get16(bytes[at + 1 ..]) != wide_mark)) return null;
            const header = containerHeader(bytes, at);
            if (wide and header.size <= narrow_size) return null;
            if (header.size > limit - header.body) return null;
            const end = header.body + header.size;
            var position = header.body;
            var count: usize = 0;
            var previous: ?[]const u8 = null;
            while (position < end) : (count += 1) {
                if (object) {
                    if (end - position < 2) return null;
                    const length = get16(bytes[position..]);
                    if (end - position - 2 < length) return null;
                    const key = bytes[position + 2 ..][0..length];
                    if (previous) |last| if (keyOrder(last, key) >= 0) return null;
                    previous = key;
                    position += 2 + length;
                }
                position = validAt(bytes, position, end, depth - 1, digits) orelse return null;
            }
            if (position != end or count != header.count) return null;
            return end;
        },
    }
}

/// validAt's out-of-line number: finite, its limbs well formed, and only a
/// value that does not fit inline (one encoding per value).
fn validLongAt(bytes: []const u8, at: usize, limit: usize, digits: usize) ?usize {
    if (bytes[at + 1] != @intFromEnum(numeric.Special.finite) or limit - at < long_header) return null;
    const length = get32(bytes[at + 6 ..]);
    if (length > limit - at - long_header) return null;
    const dscale = get16(bytes[at + 3 ..]);
    if (!numeric.validLong(bytes[at + long_header ..][0..length], dscale)) return null;
    if (length == 0 and bytes[at + 2] != 0) return null;
    const value = numberAt(bytes, at);
    if (dscale <= numeric.max_scale and numeric.coefficientDigits(&value) <= digits) return null;
    return at + long_header + length;
}

/// The number at `at`. An out-of-line one keeps its limbs in `bytes`, and is
/// valid only while they are.
pub fn numberAt(bytes: []const u8, at: usize) numeric.Numeric {
    if (bytes[at + 5] == long_mark)
        return numeric.fromLong(bytes[at + long_header ..][0..get32(bytes[at + 6 ..])], @intCast(get16(bytes[at + 3 ..])), bytes[at + 2] != 0);
    var out: numeric.Numeric = .{ .special = @enumFromInt(bytes[at + 1]), .negative = bytes[at + 2] != 0, .dscale = @intCast(get16(bytes[at + 3 ..])) };
    var raw: u256 = 0;
    const count = bytes[at + 5];
    var index: usize = count;
    while (index > 0) {
        index -= 1;
        raw = (raw << 8) | bytes[at + 6 + index];
    }
    out.setCoef(raw);
    return out;
}

pub fn stringAt(bytes: []const u8, at: usize) []const u8 {
    const header = stringHeader(bytes, at);
    return bytes[header.body..][0..header.len];
}

pub fn countAt(bytes: []const u8, at: usize) usize {
    return containerHeader(bytes, at).count;
}

/// Iterates container members (array elements, or object key/value pairs).
pub const Members = struct {
    bytes: []const u8,
    at: usize,
    end: usize,
    object: bool,

    pub fn init(bytes: []const u8, container: usize) Members {
        const header = containerHeader(bytes, container);
        return .{ .bytes = bytes, .at = header.body, .end = header.body + header.size, .object = bytes[container] == @intFromEnum(Tag.object) };
    }

    pub const Member = struct { key: []const u8 = "", value: usize };

    pub fn next(self: *Members) ?Member {
        if (self.at >= self.end) return null;
        var out: Member = .{ .value = self.at };
        if (self.object) {
            const length = get16(self.bytes[self.at..]);
            out.key = self.bytes[self.at + 2 ..][0..length];
            out.value = self.at + 2 + length;
        }
        self.at = out.value + sizeAt(self.bytes, out.value);
        return out;
    }
};

fn keyOrder(a: []const u8, b: []const u8) i8 {
    if (a.len != b.len) return if (a.len < b.len) -1 else 1;
    return types.bytesOrder(a, b);
}

pub fn Jsonb(comptime capacity: usize, comptime depth_limit: usize, comptime digits: usize) type {
    if (capacity > 65535) @compileError("JSONB values are limited to 65535 encoded bytes");
    const N = numeric.Ops(digits);
    return struct {
        pub const Buffer = struct {
            bytes: [capacity]u8 = undefined,
            len: usize = 0,
            /// Caller memory replacing `bytes` (value-heap lane: documents
            /// longer than the inline capacity); read through data().
            wide: []u8 = &.{},

            pub fn data(self: *Buffer) []u8 {
                return if (self.wide.len != 0) self.wide else &self.bytes;
            }

            pub fn written(self: *const Buffer) []const u8 {
                return if (self.wide.len != 0) self.wide[0..self.len] else self.bytes[0..self.len];
            }

            pub fn reserve(self: *Buffer, count: usize) Error![]u8 {
                const store = self.data();
                if (count > store.len - self.len) return error.TextCapacity;
                const out = store[self.len..][0..count];
                self.len += count;
                return out;
            }

            pub fn byte(self: *Buffer, value: u8) Error!void {
                (try self.reserve(1))[0] = value;
            }

            pub fn append(self: *Buffer, value: []const u8) Error!void {
                @memcpy(try self.reserve(value.len), value);
            }
        };

        // ---- parsing ----------------------------------------------------

        const Parser = struct {
            text: []const u8,
            at: usize = 0,
            /// null: validate only (JSON); otherwise unsorted JSONB output.
            out: ?*Buffer,
            depth: usize = 0,
            control: ?*types.ExecutionControl = null,

            fn skip(self: *Parser) void {
                while (self.at < self.text.len) : (self.at += 1) {
                    const c = self.text[self.at];
                    if (c != ' ' and c != '\t' and c != '\n' and c != '\r') break;
                }
            }

            fn peek(self: *const Parser) u8 {
                return if (self.at < self.text.len) self.text[self.at] else 0;
            }

            fn word(self: *Parser, expected: []const u8) Error!void {
                if (self.text.len - self.at < expected.len or !types.same(self.text[self.at..][0..expected.len], expected)) return error.InvalidTextRepresentation;
                self.at += expected.len;
            }

            fn hex(self: *Parser) Error!u21 {
                if (self.text.len - self.at < 4) return error.InvalidTextRepresentation;
                var value: u21 = 0;
                for (self.text[self.at..][0..4]) |c| {
                    const digit_value: u21 = if (c >= '0' and c <= '9') c - '0' else if (c >= 'a' and c <= 'f') c - 'a' + 10 else if (c >= 'A' and c <= 'F') c - 'A' + 10 else return error.InvalidTextRepresentation;
                    value = value * 16 + digit_value;
                }
                self.at += 4;
                return value;
            }

            fn emitCode(buffer: *Buffer, code: u21) Error!void {
                if (code < 0x80) return buffer.byte(@intCast(code));
                if (code < 0x800) {
                    try buffer.byte(@intCast(0xc0 | (code >> 6)));
                    return buffer.byte(@intCast(0x80 | (code & 0x3f)));
                }
                if (code < 0x10000) {
                    try buffer.byte(@intCast(0xe0 | (code >> 12)));
                    try buffer.byte(@intCast(0x80 | ((code >> 6) & 0x3f)));
                    return buffer.byte(@intCast(0x80 | (code & 0x3f)));
                }
                try buffer.byte(@intCast(0xf0 | (code >> 18)));
                try buffer.byte(@intCast(0x80 | ((code >> 12) & 0x3f)));
                try buffer.byte(@intCast(0x80 | ((code >> 6) & 0x3f)));
                return buffer.byte(@intCast(0x80 | (code & 0x3f)));
            }

            /// String body after the opening quote; writes {len u16, bytes}.
            fn string(self: *Parser, jsonb: bool) Error!void {
                return self.stringOf(jsonb, false);
            }

            /// A string value (wide when long) or an object key (u16 only).
            fn stringOf(self: *Parser, jsonb: bool, key: bool) Error!void {
                var header: usize = 0;
                if (self.out) |out| {
                    header = out.len;
                    _ = try out.reserve(2);
                }
                var poll_at = self.at;
                while (true) {
                    if (self.at >= poll_at) {
                        if (self.control) |control| try control.checkpoint();
                        poll_at = self.at + 256;
                    }
                    if (self.at >= self.text.len) return error.InvalidTextRepresentation;
                    const c = self.text[self.at];
                    self.at += 1;
                    if (c == '"') break;
                    if (c < 0x20) return error.InvalidTextRepresentation;
                    if (c != '\\') {
                        if (self.out) |out| try out.byte(c);
                        continue;
                    }
                    if (self.at >= self.text.len) return error.InvalidTextRepresentation;
                    const escape = self.text[self.at];
                    self.at += 1;
                    const decoded: u8 = switch (escape) {
                        '"' => '"',
                        '\\' => '\\',
                        '/' => '/',
                        'b' => 0x08,
                        'f' => 0x0c,
                        'n' => '\n',
                        'r' => '\r',
                        't' => '\t',
                        'u' => {
                            var code = try self.hex();
                            if (!jsonb and self.out == null) continue;
                            if (code >= 0xd800 and code <= 0xdbff) {
                                if (self.text.len - self.at < 2 or self.text[self.at] != '\\' or self.text[self.at + 1] != 'u') return error.InvalidTextRepresentation;
                                self.at += 2;
                                const low = try self.hex();
                                if (low < 0xdc00 or low > 0xdfff) return error.InvalidTextRepresentation;
                                code = 0x10000 + ((code - 0xd800) << 10) + (low - 0xdc00);
                            } else if (code >= 0xdc00 and code <= 0xdfff) return error.InvalidTextRepresentation;
                            if (code == 0 and jsonb) return error.UntranslatableCharacter;
                            if (self.out) |out| try emitCode(out, code);
                            continue;
                        },
                        else => return error.InvalidTextRepresentation,
                    };
                    if (self.out) |out| try out.byte(decoded);
                }
                if (self.out) |out| {
                    if (key and out.len - header - 2 >= wide_mark) return error.TextCapacity;
                    try closeString(out.data(), &out.len, header);
                }
            }

            fn number(self: *Parser) Error!void {
                const start = self.at;
                if (self.peek() == '-') self.at += 1;
                if (self.peek() == '0') {
                    self.at += 1;
                } else if (self.peek() >= '1' and self.peek() <= '9') {
                    while (types.digit(self.peek())) self.at += 1;
                } else return error.InvalidTextRepresentation;
                if (self.peek() == '.') {
                    self.at += 1;
                    if (!types.digit(self.peek())) return error.InvalidTextRepresentation;
                    while (types.digit(self.peek())) self.at += 1;
                }
                if (self.peek() == 'e' or self.peek() == 'E') {
                    self.at += 1;
                    if (self.peek() == '+' or self.peek() == '-') self.at += 1;
                    if (!types.digit(self.peek())) return error.InvalidTextRepresentation;
                    while (types.digit(self.peek())) self.at += 1;
                }
                if (self.control) |control| try control.advance((self.at - start) / 256);
                const out = self.out orelse return;
                const value = N.parse(self.text[start..self.at]) catch |err| switch (err) {
                    error.NumericValueOutOfRange => return error.NumericValueOutOfRange,
                    error.NumericCapacity => return self.longNumber(self.text[start..self.at], out),
                    else => return error.InvalidTextRepresentation,
                };
                try writeNumber(out, &value);
            }

            /// A number NUMERIC keeps out of line, its limbs built where
            /// the document holds them. TextCapacity: `out` has no room (the
            /// caller parses again into the statement value region).
            noinline fn longNumber(_: *Parser, text: []const u8, out: *Buffer) Error!void {
                const free = out.data()[out.len..];
                if (free.len < long_header) return error.TextCapacity;
                var region: types.ValueBytes = .{ .bytes = free[long_header..] };
                const value = N.parseIn(text, &region) catch |err|
                    return if (err == error.NumericCapacity) error.TextCapacity else err;
                if (!value.long) return writeNumber(out, &value);
                longHeader(free, &value);
                out.len += long_header + value.longBytes().len;
            }

            fn parseValue(self: *Parser, jsonb: bool) Error!void {
                try stack_guard.check();
                if (self.control) |control| try control.checkpoint();
                self.skip();
                switch (self.peek()) {
                    '{', '[' => {
                        const object = self.peek() == '{';
                        self.depth += 1;
                        if (self.depth > depth_limit) return error.StatementTooComplex;
                        self.at += 1;
                        var header: usize = 0;
                        if (self.out) |out| {
                            header = out.len;
                            const reserved = try out.reserve(5);
                            reserved[0] = @intFromEnum(if (object) Tag.object else Tag.array);
                        }
                        var count: usize = 0;
                        self.skip();
                        const close: u8 = if (object) '}' else ']';
                        if (self.peek() == close) {
                            self.at += 1;
                        } else while (true) {
                            if (object) {
                                self.skip();
                                if (self.peek() != '"') return error.InvalidTextRepresentation;
                                self.at += 1;
                                try self.stringOf(jsonb, true);
                                self.skip();
                                if (self.peek() != ':') return error.InvalidTextRepresentation;
                                self.at += 1;
                            }
                            try self.parseValue(jsonb);
                            count += 1;
                            self.skip();
                            if (self.peek() == ',') {
                                self.at += 1;
                                continue;
                            }
                            if (self.peek() != close) return error.InvalidTextRepresentation;
                            self.at += 1;
                            break;
                        }
                        if (self.out) |out| try closeContainer(out.data(), &out.len, header, count);
                        self.depth -= 1;
                    },
                    '"' => {
                        self.at += 1;
                        if (self.out) |out| try out.byte(@intFromEnum(Tag.string));
                        try self.string(jsonb);
                    },
                    't' => {
                        try self.word("true");
                        if (self.out) |out| try out.byte(@intFromEnum(Tag.true_value));
                    },
                    'f' => {
                        try self.word("false");
                        if (self.out) |out| try out.byte(@intFromEnum(Tag.false_value));
                    },
                    'n' => {
                        try self.word("null");
                        if (self.out) |out| try out.byte(@intFromEnum(Tag.null_value));
                    },
                    else => {
                        if (self.peek() == '-' or types.digit(self.peek())) return self.number();
                        return error.InvalidTextRepresentation;
                    },
                }
            }
        };

        pub fn writeNumber(out: *Buffer, value: *const numeric.Numeric) Error!void {
            if (value.long) {
                longHeader(try out.reserve(long_header), value);
                return out.append(value.longBytes());
            }
            var raw = value.coef();
            var coefficient: [32]u8 = undefined;
            var count: usize = 0;
            while (raw != 0) : (count += 1) {
                coefficient[count] = @truncate(raw);
                raw >>= 8;
            }
            const header = try out.reserve(6);
            header[0] = @intFromEnum(Tag.number);
            header[1] = @intFromEnum(value.special);
            header[2] = @intFromBool(value.negative);
            put16(header[3..], value.dscale);
            header[5] = @intCast(count);
            try out.append(coefficient[0..count]);
        }

        fn longHeader(header: []u8, value: *const numeric.Numeric) void {
            header[0] = @intFromEnum(Tag.number);
            header[1] = @intFromEnum(value.special);
            header[2] = @intFromBool(value.negative);
            put16(header[3..], value.dscale);
            header[5] = long_mark;
            put32(header[6..], value.longBytes().len);
        }

        /// Validates JSON text (the JSON type keeps it verbatim).
        pub fn validateJson(text: []const u8) Error!void {
            return validateJsonControlled(text, null);
        }

        pub fn validateJsonControlled(text: []const u8, control: ?*types.ExecutionControl) Error!void {
            var parser: Parser = .{ .text = text, .out = null, .control = control };
            try parser.parseValue(false);
            parser.skip();
            if (parser.at != text.len) return error.InvalidTextRepresentation;
        }

        /// Whether invalid JSON text fails at its end (json_lex's "The
        /// input string ended unexpectedly." detail).
        pub fn endedUnexpectedly(text: []const u8) bool {
            var parser: Parser = .{ .text = text, .out = null, .control = null };
            parser.parseValue(false) catch return parser.at >= text.len;
            return false;
        }

        /// IS JSON over text (json_validate): the top-level tag of valid
        /// JSON text, and whether every object has distinct keys; invalid
        /// text is InvalidTextRepresentation.
        pub fn inspectJson(text: []const u8, control: ?*types.ExecutionControl) Error!struct { tag: Tag, unique: bool } {
            var raw: Buffer = .{};
            var parser: Parser = .{ .text = text, .out = &raw, .control = control };
            try parser.parseValue(true);
            parser.skip();
            if (parser.at != text.len) return error.InvalidTextRepresentation;
            return .{ .tag = @enumFromInt(raw.bytes[0]), .unique = try uniqueKeys(raw.bytes[0..raw.len], 0, control) };
        }

        /// Whether the objects at and below `at` have distinct keys.
        fn uniqueKeys(bytes: []const u8, at: usize, control: ?*types.ExecutionControl) Error!bool {
            const tag: Tag = @enumFromInt(bytes[at]);
            if (tag != .array and tag != .object) return true;
            var members = Members.init(bytes, at);
            while (members.next()) |member| {
                if (control) |c| try c.checkpoint();
                if (tag == .object) {
                    var later = members;
                    while (later.next()) |other| if (types.same(member.key, other.key)) return false;
                }
                if (!try uniqueKeys(bytes, member.value, control)) return false;
            }
            return true;
        }

        /// Text to canonical JSONB.
        pub fn parse(text: []const u8, out: *Buffer) Error!void {
            return parseControlled(text, out, null);
        }

        pub fn parseControlled(text: []const u8, out: *Buffer, control: ?*types.ExecutionControl) Error!void {
            var raw: Buffer = .{};
            var parser: Parser = .{ .text = text, .out = &raw, .control = control };
            try parser.parseValue(true);
            parser.skip();
            if (parser.at != text.len) return error.InvalidTextRepresentation;
            out.len = 0;
            var keys: [capacity / 3 + 1]u32 = undefined;
            try canonical(raw.written(), out, &keys, control);
        }

        /// parseControlled into caller memory (value-heap lane): the raw
        /// document, its key pool and the canonical result share `region`;
        /// the result ends at the region's start. Returns its length, or
        /// TextCapacity when the region is too small.
        pub fn parseWide(text: []const u8, region: []u8, control: ?*types.ExecutionControl) Error!usize {
            var raw: Buffer = .{ .wide = region };
            var parser: Parser = .{ .text = text, .out = &raw, .control = control };
            try parser.parseValue(true);
            parser.skip();
            if (parser.at != text.len) return error.InvalidTextRepresentation;
            return canonicalWide(region, raw.len, control);
        }

        /// The canonical form of the raw document at the start of `region`,
        /// written back to the region's start (its key pool and the result
        /// follow the raw bytes meanwhile). TextCapacity: too small.
        pub fn canonicalWide(region: []u8, raw_len: usize, control: ?*types.ExecutionControl) Error!usize {
            if (raw_len > 0xffff_fff0) return error.TextCapacity;
            // A key of an object member takes at least 3 raw bytes.
            const key_start = std.mem.alignForward(usize, @intFromPtr(region.ptr) + raw_len, 4) - @intFromPtr(region.ptr);
            const key_count = raw_len / 3 + 1;
            if (key_start > region.len or key_count > (region.len - key_start) / 4) return error.TextCapacity;
            const keys: []u32 = @alignCast(std.mem.bytesAsSlice(u32, region[key_start..][0 .. key_count * 4]));
            const out_start = key_start + key_count * 4;
            if (out_start >= region.len) return error.TextCapacity;
            var out: Buffer = .{ .wide = region[out_start..] };
            try canonical(region[0..raw_len], &out, keys, control);
            std.mem.copyForwards(u8, region[0..out.len], region[out_start..][0..out.len]);
            return out.len;
        }

        fn offsetLess(bytes: []const u8, a: u32, b: u32, control: ?*types.ExecutionControl) Error!bool {
            if (control) |c| try c.checkpoint();
            const order = keyOrder(keyAt(bytes, a), keyAt(bytes, b));
            // The input offset breaks duplicate-key ties: the last input wins.
            return order < 0 or (order == 0 and a < b);
        }

        fn siftKeys(bytes: []const u8, keys: []u32, start: usize, control: ?*types.ExecutionControl) Error!void {
            var root = start;
            while (root < keys.len / 2) {
                var child = root * 2 + 1;
                if (child + 1 < keys.len and try offsetLess(bytes, keys[child], keys[child + 1], control)) child += 1;
                if (!try offsetLess(bytes, keys[root], keys[child], control)) break;
                const saved = keys[root]; keys[root] = keys[child]; keys[child] = saved;
                root = child;
            }
        }

        fn sortKeys(bytes: []const u8, keys: []u32, control: ?*types.ExecutionControl) Error!void {
            var root = keys.len / 2;
            while (root != 0) { root -= 1; try siftKeys(bytes, keys, root, control); }
            var end = keys.len;
            while (end > 1) {
                end -= 1;
                const saved = keys[0]; keys[0] = keys[end]; keys[end] = saved;
                try siftKeys(bytes, keys[0..end], 0, control);
            }
        }

        /// Iterative DFS uses one key pool for the whole document, rather than
        /// capacity-sized arrays in every recursive frame. Heapsort bounds the
        /// sorting work even for reverse-ordered or duplicate-heavy objects.
        fn canonical(bytes: []const u8, out: *Buffer, keys: []u32, control: ?*types.ExecutionControl) Error!void {
            const Frame = struct {
                members: Members,
                header: usize,
                base: usize,
                total: usize = 0,
                index: usize = 0,
                count: usize = 0,
            };
            var frames: [depth_limit + 1]Frame = undefined;
            var key_top: usize = 0;
            var depth: usize = 0;
            var pending: ?usize = 0;
            while (true) {
                if (control) |c| try c.checkpoint();
                if (pending) |at| {
                    pending = null;
                    const tag: Tag = @enumFromInt(bytes[at]);
                    if (tag != .object and tag != .array) {
                        try out.append(bytes[at..][0..sizeAt(bytes, at)]);
                    } else {
                        if (depth >= depth_limit) return error.StatementTooComplex;
                        const header = out.len;
                        (try out.reserve(5))[0] = bytes[at];
                        var frame: Frame = .{ .members = Members.init(bytes, at), .header = header, .base = key_top };
                        if (tag == .object) {
                            var members = frame.members;
                            while (members.next()) |member| {
                                if (control) |c| try c.checkpoint();
                                if (key_top == keys.len) return error.TextCapacity;
                                keys[key_top] = @intCast(member.value - member.key.len - 2);
                                key_top += 1;
                            }
                            frame.total = key_top - frame.base;
                            try sortKeys(bytes, keys[frame.base..key_top], control);
                        }
                        frames[depth] = frame;
                        depth += 1;
                    }
                }
                while (depth != 0) {
                    const frame = &frames[depth - 1];
                    if (frame.members.object) {
                        while (frame.index < frame.total) {
                            const index = frame.index;
                            frame.index += 1;
                            const offset = keys[frame.base + index];
                            if (index + 1 < frame.total and types.same(keyAt(bytes, offset), keyAt(bytes, keys[frame.base + index + 1]))) continue;
                            const key = keyAt(bytes, offset);
                            try out.append(bytes[offset..][0..2 + key.len]);
                            pending = offset + 2 + key.len;
                            frame.count += 1;
                            break;
                        }
                    } else if (frame.members.next()) |member| {
                        pending = member.value;
                        frame.count += 1;
                    }
                    if (pending != null) break;
                    try closeContainer(out.data(), &out.len, frame.header, frame.count);
                    key_top = frame.base;
                    depth -= 1;
                }
                if (pending == null and depth == 0) break;
            }
        }

        fn keyAt(bytes: []const u8, offset: usize) []const u8 {
            return bytes[offset + 2 ..][0..get16(bytes[offset..])];
        }

        // ---- output -----------------------------------------------------

        pub const Text = struct {
            bytes: []u8,
            len: usize = 0,

            pub fn append(self: *Text, value: []const u8) Error!void {
                if (value.len > self.bytes.len - self.len) return error.TextCapacity;
                @memcpy(self.bytes[self.len..][0..value.len], value);
                self.len += value.len;
            }

            pub fn byte(self: *Text, value: u8) Error!void {
                return self.append(&.{value});
            }
        };

        fn escaped(out: *Text, value: []const u8) Error!void {
            try out.byte('"');
            for (value) |c| switch (c) {
                '"' => try out.append("\\\""),
                '\\' => try out.append("\\\\"),
                0x08 => try out.append("\\b"),
                0x0c => try out.append("\\f"),
                '\n' => try out.append("\\n"),
                '\r' => try out.append("\\r"),
                '\t' => try out.append("\\t"),
                else => if (c < 0x20) {
                    const hex_digits = "0123456789abcdef";
                    try out.append(&.{ '\\', 'u', '0', '0', hex_digits[c >> 4], hex_digits[c & 15] });
                } else try out.byte(c),
            };
            try out.byte('"');
        }

        pub fn render(bytes: []const u8, at: usize, out: *Text) Error!void {
            switch (@as(Tag, @enumFromInt(bytes[at]))) {
                .null_value => try out.append("null"),
                .false_value => try out.append("false"),
                .true_value => try out.append("true"),
                .number => {
                    const value = numberAt(bytes, at);
                    if (value.long) {
                        out.len += (try N.format(&value, out.bytes[out.len..])).len;
                        return;
                    }
                    var buffer: [numeric.format_bytes]u8 = undefined;
                    try out.append(try N.format(&value, &buffer));
                },
                .string => try escaped(out, stringAt(bytes, at)),
                .array, .object => {
                    const object = bytes[at] == @intFromEnum(Tag.object);
                    try out.byte(if (object) '{' else '[');
                    var members = Members.init(bytes, at);
                    var first = true;
                    while (members.next()) |member| {
                        if (!first) try out.append(", ");
                        first = false;
                        if (object) {
                            try escaped(out, member.key);
                            try out.append(": ");
                        }
                        try render(bytes, member.value, out);
                    }
                    try out.byte(if (object) '}' else ']');
                },
            }
        }

        /// ->> text of a sub-value: strings unquoted, JSON null is SQL NULL.
        pub fn renderText(bytes: []const u8, at: usize, out: *Text) Error!bool {
            switch (@as(Tag, @enumFromInt(bytes[at]))) {
                .null_value => return false,
                .string => try out.append(stringAt(bytes, at)),
                else => try render(bytes, at, out),
            }
            return true;
        }

        // ---- operators --------------------------------------------------

        pub fn field(bytes: []const u8, key: []const u8) ?usize {
            if (bytes[0] != @intFromEnum(Tag.object)) return null;
            var members = Members.init(bytes, 0);
            while (members.next()) |member| if (types.same(member.key, key)) return member.value;
            return null;
        }

        pub fn element(bytes: []const u8, index: i64) ?usize {
            // A top-level scalar is a one-element pseudo array (PostgreSQL).
            if (scalar(bytes[0])) return if (index == 0 or index == -1) 0 else null;
            if (bytes[0] != @intFromEnum(Tag.array)) return null;
            const count: i64 = @intCast(countAt(bytes, 0));
            const wanted = if (index < 0) count + index else index;
            if (wanted < 0 or wanted >= count) return null;
            var members = Members.init(bytes, 0);
            var position: i64 = 0;
            while (members.next()) |member| : (position += 1) if (position == wanted) return member.value;
            return null;
        }

        fn subField(bytes: []const u8, at: usize, key: []const u8) ?usize {
            if (bytes[at] != @intFromEnum(Tag.object)) return null;
            var members = Members.init(bytes, at);
            while (members.next()) |member| if (types.same(member.key, key)) return member.value;
            return null;
        }

        fn subElement(bytes: []const u8, at: usize, step: []const u8) ?usize {
            if (bytes[at] != @intFromEnum(Tag.array)) return null;
            const index = pathIndex(step) orelse return null;
            const count: i64 = @intCast(countAt(bytes, at));
            const wanted = if (index < 0) count + index else index;
            if (wanted < 0 or wanted >= count) return null;
            var members = Members.init(bytes, at);
            var position: i64 = 0;
            while (members.next()) |member| : (position += 1) if (position == wanted) return member.value;
            return null;
        }

        /// jsonb_extract_path(jsonb, VARIADIC text[]) (B11 wave 7, functions
        /// lane): the value at the evaluated path steps; null when a step
        /// is NULL or the path is absent. No steps select the root.
        pub fn pathSteps(bytes: []const u8, steps: []const ?[]const u8) ?usize {
            var at: usize = 0;
            for (steps) |maybe| {
                const step = maybe orelse return null;
                at = switch (@as(Tag, @enumFromInt(bytes[at]))) {
                    .object => subField(bytes, at, step) orelse return null,
                    .array => subElement(bytes, at, step) orelse return null,
                    else => return null,
                };
            }
            return at;
        }

        /// json_extract_path[_text](json, VARIADIC text[]) (B11 wave 7,
        /// functions lane): as extractJsonControlled's path selector over
        /// evaluated steps; false for SQL NULL (a NULL step, an absent
        /// member, or JSON null requested as text).
        pub fn extractJsonSteps(text: []const u8, steps: []const ?[]const u8, as_text: bool, out: *Buffer, control: ?*types.ExecutionControl) Error!bool {
            var span = try rawDocument(text, control);
            for (steps) |maybe| {
                const step = maybe orelse return false;
                span = if (text[span.start] == '{') (try rawField(text, span, step, control)) orelse return false
                    else if (text[span.start] == '[') (try rawElement(text, span, pathIndex(step) orelse return false, control)) orelse return false
                    else return false;
            }
            out.len = 0;
            if (as_text and text[span.start] == 'n') return false;
            if (as_text and text[span.start] == '"') {
                var parser: Parser = .{ .text = text, .at = span.start + 1, .out = out, .control = control };
                try parser.string(true);
                const length = out.len - 2;
                const data = out.data();
                for (0..length) |i| data[i] = data[i + 2];
                out.len = length;
            } else try out.append(text[span.start..span.end]);
            return true;
        }

        /// JSON-text container iteration (B11 wave 7, functions lane:
        /// json_array_elements, json_each, json_object_keys, ...): a
        /// validated document's array elements or object members as raw
        /// spans of the original text; object keys are decoded into `key`
        /// (valid until the next call).
        pub const RawIterator = struct {
            parser: Parser,
            object: bool,
            done: bool = false,
            started: bool = false,
            key: Buffer = .{},

            pub const Root = enum { array, object, scalar };
            pub const Item = struct { key: []const u8 = "", start: usize, end: usize };

            /// Validates `text` (22P02) and starts at its root container.
            pub fn init(text: []const u8, control: ?*types.ExecutionControl, root: *Root) Error!RawIterator {
                const span = try rawDocument(text, control);
                const c = text[span.start];
                root.* = if (c == '[') .array else if (c == '{') .object else .scalar;
                return .{ .parser = .{ .text = text, .at = span.start + 1, .out = null, .control = control }, .object = c == '{', .done = root.* == .scalar };
            }

            pub fn next(self: *RawIterator) Error!?Item {
                if (self.done) return null;
                const p = &self.parser;
                p.skip();
                if (self.started) {
                    if (p.peek() != ',') {
                        self.done = true;
                        return null;
                    }
                    p.at += 1;
                    p.skip();
                } else {
                    self.started = true;
                    if (p.peek() == (if (self.object) @as(u8, '}') else ']')) {
                        self.done = true;
                        return null;
                    }
                }
                var key: []const u8 = "";
                if (self.object) {
                    p.at += 1;
                    self.key.len = 0;
                    p.out = &self.key;
                    try p.string(true);
                    p.out = null;
                    key = self.key.bytes[2..self.key.len];
                    p.skip();
                    p.at += 1;
                    p.skip();
                }
                const start = p.at;
                try p.parseValue(true);
                return .{ .key = key, .start = start, .end = p.at };
            }
        };

        /// The text of a raw JSON value as the *_text functions give it: a
        /// string unescaped, null false (SQL NULL), anything else as is.
        pub fn rawText(text: []const u8, start: usize, end: usize, out: *Buffer, control: ?*types.ExecutionControl) Error!bool {
            out.len = 0;
            if (text[start] == 'n') return false;
            if (text[start] == '"') {
                var parser: Parser = .{ .text = text, .at = start + 1, .out = out, .control = control };
                try parser.string(true);
                const length = out.len - 2;
                const data = out.data();
                for (0..length) |i| data[i] = data[i + 2];
                out.len = length;
                return true;
            }
            try out.append(text[start..end]);
            return true;
        }

        /// A raw JSON value parsed into JSONB (populate into a jsonb column).
        pub fn rawToJsonb(text: []const u8, start: usize, end: usize, out: *Buffer, control: ?*types.ExecutionControl) Error!void {
            return parseControlled(text[start..end], out, control);
        }

        /// json_array_length over JSON text (B11 wave 7, functions lane):
        /// 22023 for an object or a scalar (`scalar` tells which).
        pub fn jsonArrayLength(text: []const u8, control: ?*types.ExecutionControl, scalar_root: *bool) Error!?i64 {
            const span = try rawDocument(text, control);
            if (text[span.start] != '[') {
                scalar_root.* = text[span.start] != '{';
                return null;
            }
            var scan: Parser = .{ .text = text, .at = span.start + 1, .out = null, .control = control };
            var count: i64 = 0;
            scan.skip();
            while (scan.peek() != ']') {
                try scan.parseValue(true);
                count += 1;
                scan.skip();
                if (scan.peek() == ']') break;
                scan.at += 1;
                scan.skip();
            }
            return count;
        }

        /// #> over a '{a,b,...}' text-array literal; null when absent.
        pub fn path(bytes: []const u8, literal: []const u8) Error!?usize {
            var items: [32][]const u8 = undefined;
            const count = try parsePath(literal, &items);
            var at: usize = 0;
            for (items[0..count]) |step| {
                at = switch (@as(Tag, @enumFromInt(bytes[at]))) {
                    .object => subField(bytes, at, step) orelse return null,
                    .array => subElement(bytes, at, step) orelse return null,
                    else => return null,
                };
            }
            return at;
        }

        /// A text[] literal `{a,"b c",1}` (no NULL elements, no nesting).
        pub fn parsePath(literal: []const u8, items: *[32][]const u8) Error!usize {
            var start: usize = 0;
            var end = literal.len;
            while (start < end and literal[start] == ' ') start += 1;
            while (end > start and literal[end - 1] == ' ') end -= 1;
            if (end - start < 2 or literal[start] != '{' or literal[end - 1] != '}') return error.InvalidTextRepresentation;
            var at = start + 1;
            const close = end - 1;
            var count: usize = 0;
            while (at < close and literal[at] == ' ') at += 1;
            if (at == close) return 0;
            while (true) {
                while (at < close and literal[at] == ' ') at += 1;
                var item_start = at;
                var item_end = at;
                if (at < close and literal[at] == '"') {
                    item_start = at + 1;
                    at += 1;
                    while (at < close and literal[at] != '"') : (at += 1) if (literal[at] == '\\') return error.UnsupportedStatement;
                    if (at >= close) return error.InvalidTextRepresentation;
                    item_end = at;
                    at += 1;
                } else {
                    while (at < close and literal[at] != ',') : (at += 1) {
                        if (literal[at] == '{' or literal[at] == '}' or literal[at] == '"' or literal[at] == '\\') return error.InvalidTextRepresentation;
                    }
                    item_end = at;
                    while (item_end > item_start and literal[item_end - 1] == ' ') item_end -= 1;
                    if (item_end == item_start) return error.InvalidTextRepresentation;
                    if (types.keyword(literal[item_start..item_end], "null")) return error.UnsupportedStatement;
                }
                if (count == items.len) return error.TextCapacity;
                items[count] = literal[item_start..item_end];
                count += 1;
                while (at < close and literal[at] == ' ') at += 1;
                if (at == close) break;
                if (literal[at] != ',') return error.InvalidTextRepresentation;
                at += 1;
            }
            return count;
        }

        fn startContainer(out: *Buffer, tag: Tag) Error!void {
            out.len = 0;
            const header = try out.reserve(5);
            header[0] = @intFromEnum(tag);
        }

        fn finishContainer(out: *Buffer, count: usize) void {
            put16(out.bytes[1..], count);
            put16(out.bytes[3..], out.len - 5);
        }

        fn copyMember(out: *Buffer, bytes: []const u8, member: Members.Member, object: bool) Error!void {
            if (object) {
                put16(try out.reserve(2), member.key.len);
                try out.append(member.key);
            }
            try out.append(bytes[member.value..][0..sizeAt(bytes, member.value)]);
        }

        fn depthFits(bytes: []const u8, at: usize, depth: usize, control: ?*types.ExecutionControl) Error!bool {
            if (control) |c| try c.checkpoint();
            if (bytes[at] != @intFromEnum(Tag.object) and bytes[at] != @intFromEnum(Tag.array)) return true;
            if (depth == 0) return false;
            var members = Members.init(bytes, at);
            while (members.next()) |member| if (!try depthFits(bytes, member.value, depth - 1, control)) return false;
            return true;
        }

        /// Shallow JSONB concatenation. Inputs are canonical and do not alias
        /// the caller-owned output. Object merge is linear, with right wins.
        pub fn concat(a: []const u8, b: []const u8, out: *Buffer) Error!void {
            return concatControlled(a, b, out, null);
        }

        pub fn concatControlled(a: []const u8, b: []const u8, out: *Buffer, control: ?*types.ExecutionControl) Error!void {
            const objects = tagOf(a) == .object and tagOf(b) == .object;
            try startContainer(out, if (objects) .object else .array);
            var count: usize = 0;
            if (objects) {
                var ai = Members.init(a, 0);
                var bi = Members.init(b, 0);
                var av = ai.next();
                var bv = bi.next();
                while (av != null or bv != null) {
                    if (control) |c| try c.checkpoint();
                    const order: i8 = if (av == null) 1 else if (bv == null) -1 else keyOrder(av.?.key, bv.?.key);
                    if (order < 0) {
                        try copyMember(out, a, av.?, true);
                        av = ai.next();
                    } else {
                        try copyMember(out, b, bv.?, true);
                        bv = bi.next();
                        if (order == 0) av = ai.next();
                    }
                    count += 1;
                }
            } else {
                for ([_][]const u8{ a, b }) |bytes| {
                    if (tagOf(bytes) == .array) {
                        try out.append(bytes[5..]);
                        count += countAt(bytes, 0);
                    } else {
                        try out.append(bytes);
                        count += 1;
                    }
                }
            }
            finishContainer(out, count);
            if (!try depthFits(out.bytes[0..out.len], 0, depth_limit, control)) return error.StatementTooComplex;
        }

        pub const JsonSelector = union(enum) { field: []const u8, index: i64, path: []const u8 };
        const RawSpan = struct { start: usize, end: usize };

        /// Extraction decodes escapes throughout the document like PostgreSQL,
        /// but returns the original lexical substring (JSON is not JSONB).
        fn rawDocument(text: []const u8, control: ?*types.ExecutionControl) Error!RawSpan {
            var parser: Parser = .{ .text = text, .out = null, .control = control };
            parser.skip();
            const start = parser.at;
            try parser.parseValue(true);
            const end = parser.at;
            parser.skip();
            if (parser.at != text.len) return error.InvalidTextRepresentation;
            return .{ .start = start, .end = end };
        }

        fn rawField(text: []const u8, span: RawSpan, key: []const u8, control: ?*types.ExecutionControl) Error!?RawSpan {
            if (text[span.start] != '{') return null;
            var parser: Parser = .{ .text = text, .at = span.start + 1, .out = null, .control = control };
            var found: ?RawSpan = null;
            parser.skip();
            while (parser.peek() != '}') {
                if (parser.peek() != '"') return error.InvalidTextRepresentation;
                parser.at += 1;
                var decoded: Buffer = .{};
                parser.out = &decoded;
                try parser.string(true);
                parser.out = null;
                const matches = types.same(decoded.bytes[2..decoded.len], key);
                parser.skip();
                if (parser.peek() != ':') return error.InvalidTextRepresentation;
                parser.at += 1;
                parser.skip();
                const start = parser.at;
                try parser.parseValue(true);
                if (matches) found = .{ .start = start, .end = parser.at };
                parser.skip();
                if (parser.peek() == '}') break;
                if (parser.peek() != ',') return error.InvalidTextRepresentation;
                parser.at += 1;
                parser.skip();
            }
            return found;
        }

        fn rawElement(text: []const u8, span: RawSpan, index: i64, control: ?*types.ExecutionControl) Error!?RawSpan {
            if (text[span.start] != '[') return null;
            var wanted = index;
            if (wanted < 0) {
                var scan: Parser = .{ .text = text, .at = span.start + 1, .out = null, .control = control };
                var count: i64 = 0;
                scan.skip();
                while (scan.peek() != ']') {
                    try scan.parseValue(true);
                    count += 1;
                    scan.skip();
                    if (scan.peek() == ']') break;
                    scan.at += 1;
                    scan.skip();
                }
                wanted += count;
            }
            if (wanted < 0) return null;
            var parser: Parser = .{ .text = text, .at = span.start + 1, .out = null, .control = control };
            var position: i64 = 0;
            parser.skip();
            while (parser.peek() != ']') : (position += 1) {
                const start = parser.at;
                try parser.parseValue(true);
                if (position == wanted) return .{ .start = start, .end = parser.at };
                parser.skip();
                if (parser.peek() == ']') break;
                parser.at += 1;
                parser.skip();
            }
            return null;
        }

        /// An array index path step, or null when it is not an integer.
        pub fn pathIndex(step: []const u8) ?i64 {
            var at: usize = 0;
            while (at < step.len and (step[at] == ' ' or (step[at] >= 9 and step[at] <= 13))) at += 1;
            var negative = false;
            if (at < step.len and (step[at] == '-' or step[at] == '+')) {
                negative = step[at] == '-';
                at += 1;
            }
            if (at == step.len) return null;
            var number: i64 = 0;
            const limit: i64 = if (negative) 2147483648 else 2147483647;
            while (at < step.len) : (at += 1) {
                if (!types.digit(step[at])) return null;
                const digit: i64 = step[at] - '0';
                if (number > @divTrunc(limit - digit, 10)) return null;
                number = number * 10 + digit;
            }
            return if (negative) -number else number;
        }

        /// Returns false for SQL NULL (missing member, wrong structure, or
        /// JSON null requested as text). An empty path selects the root.
        pub fn extractJson(text: []const u8, selector: JsonSelector, as_text: bool, out: *Buffer) Error!bool {
            return extractJsonControlled(text, selector, as_text, out, null);
        }

        pub fn extractJsonControlled(text: []const u8, selector: JsonSelector, as_text: bool, out: *Buffer, control: ?*types.ExecutionControl) Error!bool {
            var span = try rawDocument(text, control);
            switch (selector) {
                .field => |key| span = (try rawField(text, span, key, control)) orelse return false,
                .index => |index| span = (try rawElement(text, span, index, control)) orelse return false,
                .path => |literal| {
                    var items: [32][]const u8 = undefined;
                    const count = try parsePath(literal, &items);
                    for (items[0..count]) |step| {
                        span = if (text[span.start] == '{') (try rawField(text, span, step, control)) orelse return false
                            else if (text[span.start] == '[') (try rawElement(text, span, pathIndex(step) orelse return false, control)) orelse return false
                            else return false;
                    }
                },
            }
            out.len = 0;
            if (as_text and text[span.start] == 'n') return false;
            if (as_text and text[span.start] == '"') {
                var parser: Parser = .{ .text = text, .at = span.start + 1, .out = out, .control = control };
                try parser.string(true);
                const length = out.len - 2;
                const data = out.data();
                for (0..length) |i| data[i] = data[i + 2];
                out.len = length;
            } else try out.append(text[span.start..span.end]);
            return true;
        }

        /// The `?` operator.
        pub fn exists(bytes: []const u8, key: []const u8) bool {
            switch (@as(Tag, @enumFromInt(bytes[0]))) {
                .object => return field(bytes, key) != null,
                .array => {
                    var members = Members.init(bytes, 0);
                    while (members.next()) |member| {
                        if (bytes[member.value] == @intFromEnum(Tag.string) and types.same(stringAt(bytes, member.value), key)) return true;
                    }
                    return false;
                },
                .string => return types.same(stringAt(bytes, 0), key),
                else => return false,
            }
        }

        fn scalar(tag: u8) bool {
            return tag != @intFromEnum(Tag.array) and tag != @intFromEnum(Tag.object);
        }

        fn scalarEqual(a: []const u8, ai: usize, b: []const u8, bi: usize) bool {
            if (a[ai] != b[bi]) return false;
            return switch (@as(Tag, @enumFromInt(a[ai]))) {
                .number => blk: {
                    const left = numberAt(a, ai);
                    const right = numberAt(b, bi);
                    break :blk N.compare(&left, &right) == 0;
                },
                .string => types.same(stringAt(a, ai), stringAt(b, bi)),
                else => true,
            };
        }

        /// JsonbDeepContains: does `a` (at ai) contain `b` (at bi)?
        fn deepContains(a: []const u8, ai: usize, b: []const u8, bi: usize) bool {
            if (a[ai] != b[bi]) return false;
            if (a[ai] == @intFromEnum(Tag.object)) {
                var wanted = Members.init(b, bi);
                while (wanted.next()) |pair| {
                    const found = subField(a, ai, pair.key) orelse return false;
                    if (scalar(b[pair.value])) {
                        if (!scalarEqual(a, found, b, pair.value)) return false;
                    } else if (!deepContains(a, found, b, pair.value)) return false;
                }
                return true;
            }
            if (a[ai] == @intFromEnum(Tag.array)) {
                var wanted = Members.init(b, bi);
                outer: while (wanted.next()) |item| {
                    var have = Members.init(a, ai);
                    while (have.next()) |candidate| {
                        if (scalar(b[item.value])) {
                            if (scalarEqual(a, candidate.value, b, item.value)) continue :outer;
                        } else if (a[candidate.value] == b[item.value] and deepContains(a, candidate.value, b, item.value)) continue :outer;
                    }
                    return false;
                }
                return true;
            }
            return scalarEqual(a, ai, b, bi);
        }

        /// The `@>` operator over whole values (top-level scalars are
        /// one-element pseudo arrays, as in PostgreSQL).
        pub fn contains(a: []const u8, b: []const u8) bool {
            const a_scalar = scalar(a[0]);
            const b_scalar = scalar(b[0]);
            if (a_scalar and b_scalar) return scalarEqual(a, 0, b, 0);
            if (a_scalar) return false;
            if (b_scalar) {
                if (a[0] != @intFromEnum(Tag.array)) return false;
                var have = Members.init(a, 0);
                while (have.next()) |candidate| if (scalarEqual(a, candidate.value, b, 0)) return true;
                return false;
            }
            return deepContains(a, 0, b, 0);
        }

        fn typeRank(tag: u8) u8 {
            // jbvNull < jbvString < jbvNumeric < jbvBool < array < object.
            return switch (@as(Tag, @enumFromInt(tag))) {
                .null_value => 0,
                .string => 1,
                .number => 2,
                .false_value, .true_value => 3,
                .array => 16,
                .object => 17,
            };
        }

        fn compareScalar(a: []const u8, ai: usize, b: []const u8, bi: usize) i8 {
            const ra = typeRank(a[ai]);
            const rb = typeRank(b[bi]);
            if (ra != rb) return if (ra < rb) -1 else 1;
            return switch (@as(Tag, @enumFromInt(a[ai]))) {
                .null_value => 0,
                .string => types.bytesOrder(stringAt(a, ai), stringAt(b, bi)),
                .number => blk: {
                    const left = numberAt(a, ai);
                    const right = numberAt(b, bi);
                    break :blk N.compare(&left, &right);
                },
                .false_value, .true_value => if (a[ai] == b[bi]) 0 else if (a[ai] < b[bi]) -1 else 1,
                else => unreachable,
            };
        }

        const Shape = struct { rank: u8, count: usize, raw: bool };

        fn shapeOf(bytes: []const u8, at: usize, top: bool) Shape {
            if (scalar(bytes[at])) return .{ .rank = 16, .count = 1, .raw = top };
            return .{ .rank = typeRank(bytes[at]), .count = countAt(bytes, at), .raw = false };
        }

        fn compareContainer(a: []const u8, ai: usize, b: []const u8, bi: usize, top: bool) i8 {
            const sa = shapeOf(a, ai, top);
            const sb = shapeOf(b, bi, top);
            if (sa.rank != sb.rank) return if (sa.rank < sb.rank) -1 else 1;
            var result: i8 = 0;
            if (sa.raw != sb.raw) result = if (sa.raw) -1 else 1;
            if (sa.count != sb.count) result = if (sa.count > sb.count) 1 else -1;
            if (result != 0) return result;
            if (sa.raw) return compareScalar(a, ai, b, bi);
            var left = Members.init(a, ai);
            var right = Members.init(b, bi);
            while (left.next()) |l| {
                const r = right.next().?;
                if (left.object) {
                    const order = types.bytesOrder(l.key, r.key);
                    if (order != 0) return order;
                }
                const lv = l.value;
                const rv = r.value;
                if (scalar(a[lv]) and scalar(b[rv])) {
                    const order = compareScalar(a, lv, b, rv);
                    if (order != 0) return order;
                } else if (scalar(a[lv]) != scalar(b[rv])) {
                    // A scalar element against a container: by type.
                    const ra = typeRank(a[lv]);
                    const rb = typeRank(b[rv]);
                    if (ra != rb) return if (ra < rb) -1 else 1;
                } else {
                    const order = compareContainer(a, lv, b, rv, false);
                    if (order != 0) return order;
                }
            }
            return 0;
        }

        /// btree order of whole values.
        pub fn compare(a: []const u8, b: []const u8) i8 {
            return compareContainer(a, 0, b, 0, true);
        }

        /// Hash consistent with compare (number scale ignored).
        pub fn hash(bytes: []const u8, at: usize, code: *u64) void {
            const mix = struct {
                fn byte(state: *u64, value: u8) void {
                    state.* = (state.* ^ value) *% 1099511628211;
                }
            };
            mix.byte(code, typeRank(bytes[at]));
            switch (@as(Tag, @enumFromInt(bytes[at]))) {
                .number => {
                    const value = numberAt(bytes, at);
                    for (N.hashKey(&value)) |limb| {
                        var bits = limb;
                        for (0..8) |_| {
                            mix.byte(code, @truncate(bits));
                            bits >>= 8;
                        }
                    }
                },
                .string => for (stringAt(bytes, at)) |c| mix.byte(code, c),
                .array, .object => {
                    var members = Members.init(bytes, at);
                    while (members.next()) |member| {
                        for (member.key) |c| mix.byte(code, c);
                        hash(bytes, member.value, code);
                    }
                },
                else => {},
            }
        }

        pub fn typeName(bytes: []const u8) []const u8 {
            return switch (@as(Tag, @enumFromInt(bytes[0]))) {
                .null_value => "null",
                .false_value, .true_value => "boolean",
                .number => "number",
                .string => "string",
                .array => "array",
                .object => "object",
            };
        }

        /// jsonb_array_length: arrays only (22023 otherwise).
        pub fn arrayLength(bytes: []const u8) Error!i64 {
            if (bytes[0] != @intFromEnum(Tag.array)) return error.InvalidParameterValue;
            return @intCast(countAt(bytes, 0));
        }

        /// A self-contained sub-value as its own JSONB value.
        pub fn copyValue(bytes: []const u8, at: usize, out: []u8) []const u8 {
            const size = sizeAt(bytes, at);
            @memcpy(out[0..size], bytes[at..][0..size]);
            return out[0..size];
        }

        // ---- modification (B11 json-agg lane, after jsonfuncs.c) ---------
        //
        // Every function writes a fresh value into a caller-owned Buffer;
        // recursion follows the (validated, depth-bounded) document and
        // polls the execution control at every member.

        /// setPath operations: jsonb_set (create / replace), jsonb_insert
        /// (insert before / after) and #- (delete).
        pub const PathOp = enum { create, replace, insert_before, insert_after, delete };

        /// Path elements a setPath can reach: one per nesting level.
        pub const max_path: usize = depth_limit + 1;

        /// One JSONB scalar or string encoding for builders.
        pub fn writeString(out: *Buffer, value: []const u8) Error!void {
            const wide = value.len >= wide_mark;
            const header = try out.reserve(if (wide) 7 else 3);
            header[0] = @intFromEnum(Tag.string);
            put16(header[1..], if (wide) wide_mark else value.len);
            if (wide) put32(header[3..], value.len);
            try out.append(value);
        }

        /// Starts an array or object; returns its header offset.
        pub fn beginContainer(out: *Buffer, object: bool) Error!usize {
            const header = out.len;
            const bytes = try out.reserve(5);
            bytes[0] = @intFromEnum(if (object) Tag.object else Tag.array);
            return header;
        }

        pub fn endContainer(out: *Buffer, header: usize, count: usize) Error!void {
            return closeContainer(out.data(), &out.len, header, count);
        }

        /// An object key (inside an object being built).
        pub fn writeKey(out: *Buffer, key: []const u8) Error!void {
            if (key.len > 0xffff) return error.TextCapacity;
            put16(try out.reserve(2), key.len);
            try out.append(key);
        }

        /// Sorts and deduplicates the objects of a built value (canonical form).
        pub fn canonicalize(raw: []const u8, out: *Buffer, control: ?*types.ExecutionControl) Error!void {
            out.len = 0;
            var keys: [capacity / 3 + 1]u32 = undefined;
            try canonical(raw, out, &keys, control);
        }

        /// strtoint of a jsonb_set/#- array path element: leading
        /// whitespace, a sign and decimal digits in int4 range (22P02 else).
        fn pathIndexStrict(text: []const u8) Error!i64 {
            var at: usize = 0;
            while (at < text.len and (text[at] == ' ' or (text[at] >= 0x09 and text[at] <= 0x0d))) at += 1;
            var negative = false;
            if (at < text.len and (text[at] == '+' or text[at] == '-')) {
                negative = text[at] == '-';
                at += 1;
            }
            if (at == text.len) return error.InvalidTextRepresentation;
            var value: i64 = 0;
            while (at < text.len) : (at += 1) {
                const c = text[at];
                if (c < '0' or c > '9') return error.InvalidTextRepresentation;
                value = value * 10 + (c - '0');
                if (value > 2147483648) return error.InvalidTextRepresentation;
            }
            if (negative) value = -value;
            if (value > 2147483647 or value < -2147483648) return error.InvalidTextRepresentation;
            return value;
        }

        /// jsonb_set / jsonb_insert / #- over a non-scalar document (the
        /// caller checks the root): `path` holds the first elements of a
        /// path of `path_len`; `value` is one encoded JSONB value (unused
        /// for delete). The result is canonical (new keys sorted).
        pub fn setPath(bytes: []const u8, steps: []const ?[]const u8, path_len: usize, op: PathOp, value: []const u8, out: *Buffer, control: ?*types.ExecutionControl) Error!void {
            var raw: Buffer = .{};
            try setLevel(bytes, 0, steps, path_len, 0, op, value, &raw, control);
            try canonicalize(raw.bytes[0..raw.len], out, control);
        }

        /// setPath into caller memory (value-heap lane): the result is at
        /// the start of `region`; returns its length (TextCapacity: the
        /// region is too small).
        pub fn setPathWide(bytes: []const u8, steps: []const ?[]const u8, path_len: usize, op: PathOp, value: []const u8, region: []u8, control: ?*types.ExecutionControl) Error!usize {
            var raw: Buffer = .{ .wide = region };
            try setLevel(bytes, 0, steps, path_len, 0, op, value, &raw, control);
            return canonicalWide(region, raw.len, control);
        }

        fn setLevel(bytes: []const u8, at: usize, steps: []const ?[]const u8, path_len: usize, level: usize, op: PathOp, value: []const u8, out: *Buffer, control: ?*types.ExecutionControl) Error!void {
            if (control) |c| try c.checkpoint();
            if (level >= steps.len) return error.StatementTooComplex;
            // setPath: a NULL path step is 22004 where it is reached.
            const step = steps[level] orelse return error.NullValueNotAllowed;
            const last = level + 1 == path_len;
            const creating = op == .create or op == .insert_before or op == .insert_after;
            switch (@as(Tag, @enumFromInt(bytes[at]))) {
                .object => {
                    const header = try beginContainer(out, true);
                    const count = countAt(bytes, at);
                    var written: usize = 0;
                    var done = false;
                    if (count == 0 and creating and last) {
                        try writeKey(out, step);
                        try out.append(value);
                        written += 1;
                    }
                    var members = Members.init(bytes, at);
                    var index: usize = 0;
                    while (members.next()) |member| : (index += 1) {
                        if (control) |c| try c.checkpoint();
                        if (!done and types.same(member.key, step)) {
                            done = true;
                            if (last) {
                                // jsonb_insert never redefines a key (22023).
                                if (op == .insert_before or op == .insert_after) return error.InvalidParameterValue;
                                if (op != .delete) {
                                    try writeKey(out, step);
                                    try out.append(value);
                                    written += 1;
                                }
                            } else {
                                try writeKey(out, member.key);
                                try setLevel(bytes, member.value, steps, path_len, level + 1, op, value, out, control);
                                written += 1;
                            }
                            continue;
                        }
                        if (creating and !done and last and index + 1 == count) {
                            try writeKey(out, step);
                            try out.append(value);
                            written += 1;
                        }
                        try copyMember(out, bytes, member, true);
                        written += 1;
                    }
                    try endContainer(out, header, written);
                },
                .array => {
                    const count: i64 = @intCast(countAt(bytes, at));
                    var index = try pathIndexStrict(step);
                    const minimum: i64 = -2147483648;
                    if (index < 0) index = if (-index > count) minimum else count + index;
                    if (index > 0 and index > count) index = count;
                    const header = try beginContainer(out, false);
                    var written: usize = 0;
                    var done = false;
                    if ((index == minimum or count == 0) and last and creating) {
                        try out.append(value);
                        written += 1;
                        done = true;
                    }
                    var members = Members.init(bytes, at);
                    var position: i64 = 0;
                    while (members.next()) |member| : (position += 1) {
                        if (control) |c| try c.checkpoint();
                        if (position != index) {
                            try copyMember(out, bytes, member, false);
                            written += 1;
                            continue;
                        }
                        if (!last) {
                            try setLevel(bytes, member.value, steps, path_len, level + 1, op, value, out, control);
                            written += 1;
                            continue;
                        }
                        if (op == .insert_before or op == .create) {
                            try out.append(value);
                            written += 1;
                        }
                        if (op == .insert_after or op == .insert_before) {
                            try copyMember(out, bytes, member, false);
                            written += 1;
                        }
                        if (op == .insert_after or op == .replace) {
                            try out.append(value);
                            written += 1;
                        }
                        done = true;
                    }
                    if (creating and !done and last) {
                        try out.append(value);
                        written += 1;
                    }
                    try endContainer(out, header, written);
                },
                else => try out.append(bytes[at..][0..sizeAt(bytes, at)]),
            }
        }

        /// jsonb subscript assignment (jsonb_set_element: setPath with
        /// CREATE | FILL_GAPS | CONSISTENT_POSITION): missing keys and
        /// whole missing paths are created (an integer-looking step opens an
        /// array padded with nulls), an index beyond an array's end pads
        /// it with nulls, a negative index before its start and any step
        /// into a scalar are 22023. The result is canonical.
        pub fn assignPath(bytes: []const u8, steps: []const []const u8, value: []const u8, out: *Buffer, control: ?*types.ExecutionControl) Error!void {
            if (steps.len == 0 or steps.len > max_path) return error.StatementTooComplex;
            const tag: Tag = @enumFromInt(bytes[0]);
            if (tag != .object and tag != .array) return error.InvalidParameterValue;
            var raw: Buffer = .{};
            try assignLevel(bytes, 0, steps, 0, value, &raw, control);
            try canonicalize(raw.bytes[0..raw.len], out, control);
        }

        /// assignPath into caller memory (value-heap lane): the result is at
        /// the start of `region`; returns its length (TextCapacity: the
        /// region is too small).
        pub fn assignPathWide(bytes: []const u8, steps: []const []const u8, value: []const u8, region: []u8, control: ?*types.ExecutionControl) Error!usize {
            if (steps.len == 0 or steps.len > max_path) return error.StatementTooComplex;
            const tag: Tag = @enumFromInt(bytes[0]);
            if (tag != .object and tag != .array) return error.InvalidParameterValue;
            var raw: Buffer = .{ .wide = region };
            try assignLevel(bytes, 0, steps, 0, value, &raw, control);
            return canonicalWide(region, raw.len, control);
        }

        /// strtoint of a path step (`badp == c || *badp != '\0'`).
        fn stepIndex(text: []const u8) ?i64 {
            return pathIndexStrict(text) catch null;
        }

        fn writeNulls(out: *Buffer, count: i64) Error!void {
            var left = count;
            while (left > 0) : (left -= 1) try out.append(&.{@intFromEnum(Tag.null_value)});
        }

        fn assignLevel(bytes: []const u8, at: usize, steps: []const []const u8, level: usize, value: []const u8, out: *Buffer, control: ?*types.ExecutionControl) Error!void {
            if (control) |c| try c.checkpoint();
            const step = steps[level];
            const last = level + 1 == steps.len;
            switch (@as(Tag, @enumFromInt(bytes[at]))) {
                .object => {
                    const header = try beginContainer(out, true);
                    const count = countAt(bytes, at);
                    var written: usize = 0;
                    var done = false;
                    if (count == 0 and last) {
                        try writeKey(out, step);
                        try out.append(value);
                        written += 1;
                        done = true;
                    }
                    var members = Members.init(bytes, at);
                    var index: usize = 0;
                    while (members.next()) |member| : (index += 1) {
                        if (control) |c| try c.checkpoint();
                        if (!done and types.same(member.key, step)) {
                            done = true;
                            try writeKey(out, member.key);
                            if (last) try out.append(value) else try assignLevel(bytes, member.value, steps, level + 1, value, out, control);
                            written += 1;
                            continue;
                        }
                        if (!done and last and index + 1 == count) {
                            try writeKey(out, step);
                            try out.append(value);
                            written += 1;
                            done = true;
                        }
                        try copyMember(out, bytes, member, true);
                        written += 1;
                    }
                    if (!done and !last) {
                        try writeKey(out, step);
                        try pushPath(steps, level, value, out);
                        written += 1;
                    }
                    try endContainer(out, header, written);
                },
                .array => {
                    const count: i64 = @intCast(countAt(bytes, at));
                    var index = stepIndex(step) orelse return error.InvalidTextRepresentation;
                    if (index < 0) {
                        if (-index > count) return error.InvalidParameterValue;
                        index = count + index;
                    }
                    const header = try beginContainer(out, false);
                    var written: usize = 0;
                    var done = false;
                    if (count == 0 and last) {
                        try writeNulls(out, index);
                        written += @intCast(@max(index, 0));
                        try out.append(value);
                        written += 1;
                        done = true;
                    }
                    var members = Members.init(bytes, at);
                    var position: i64 = 0;
                    while (members.next()) |member| : (position += 1) {
                        if (control) |c| try c.checkpoint();
                        if (position == index) {
                            done = true;
                            if (last) try out.append(value) else try assignLevel(bytes, member.value, steps, level + 1, value, out, control);
                            written += 1;
                            continue;
                        }
                        try copyMember(out, bytes, member, false);
                        written += 1;
                    }
                    if (!done and last) {
                        if (index > count) {
                            try writeNulls(out, index - count);
                            written += @intCast(index - count);
                        }
                        try out.append(value);
                        written += 1;
                        done = true;
                    }
                    if (!done and !last) {
                        if (index > count) {
                            try writeNulls(out, index - count);
                            written += @intCast(index - count);
                        }
                        try pushPath(steps, level, value, out);
                        written += 1;
                    }
                    try endContainer(out, header, written);
                },
                // A step into a scalar (setPath with FILL_GAPS).
                else => return error.InvalidParameterValue,
            }
        }

        /// push_path: the containers of steps[level + 1 ..] (an array
        /// padded with nulls for an integer step, else an object), the value
        /// innermost.
        fn pushPath(steps: []const []const u8, level: usize, value: []const u8, out: *Buffer) Error!void {
            var headers: [max_path]usize = undefined;
            var counts: [max_path]usize = undefined;
            var depth: usize = 0;
            for (steps[level + 1 ..]) |step| {
                if (stepIndex(step)) |index| {
                    headers[depth] = try beginContainer(out, false);
                    try writeNulls(out, index);
                    counts[depth] = @intCast(@max(index, 0) + 1);
                } else {
                    headers[depth] = try beginContainer(out, true);
                    try writeKey(out, step);
                    counts[depth] = 1;
                }
                depth += 1;
            }
            try out.append(value);
            while (depth > 0) {
                depth -= 1;
                try endContainer(out, headers[depth], counts[depth]);
            }
        }

        fn listed(keys: []const ?[]const u8, value: []const u8) bool {
            for (keys) |key| if (key) |text| if (types.same(text, value)) return true;
            return false;
        }

        /// jsonb - text / jsonb - text[]: top-level object keys, or string
        /// array elements, equal to a non-NULL key (22023 on a scalar).
        pub fn deleteKeys(bytes: []const u8, keys: []const ?[]const u8, out: *Buffer, control: ?*types.ExecutionControl) Error!void {
            if (scalar(bytes[0])) return error.InvalidParameterValue;
            out.len = 0;
            const object = bytes[0] == @intFromEnum(Tag.object);
            const header = try beginContainer(out, object);
            var written: usize = 0;
            var members = Members.init(bytes, 0);
            while (members.next()) |member| {
                if (control) |c| try c.checkpoint();
                if (object and listed(keys, member.key)) continue;
                if (!object and bytes[member.value] == @intFromEnum(Tag.string) and listed(keys, stringAt(bytes, member.value))) continue;
                try copyMember(out, bytes, member, object);
                written += 1;
            }
            try endContainer(out, header, written);
        }

        /// jsonb - integer: one array element (negative from the end);
        /// 22023 on a scalar or an object.
        pub fn deleteIndex(bytes: []const u8, index_in: i64, out: *Buffer, control: ?*types.ExecutionControl) Error!void {
            if (scalar(bytes[0])) return error.InvalidParameterValue;
            if (bytes[0] == @intFromEnum(Tag.object)) return error.InvalidParameterValue;
            const count: i64 = @intCast(countAt(bytes, 0));
            var index = index_in;
            if (index < 0) index = if (-index > count) count else count + index;
            out.len = 0;
            const header = try beginContainer(out, false);
            var written: usize = 0;
            var members = Members.init(bytes, 0);
            var position: i64 = 0;
            while (members.next()) |member| : (position += 1) {
                if (control) |c| try c.checkpoint();
                if (position == index) continue;
                try copyMember(out, bytes, member, false);
                written += 1;
            }
            try endContainer(out, header, written);
        }

        /// jsonb_strip_nulls: object fields whose value is null, at every
        /// level; with `arrays` also null array elements.
        pub fn stripNulls(bytes: []const u8, at: usize, arrays: bool, out: *Buffer, control: ?*types.ExecutionControl) Error!void {
            if (control) |c| try c.checkpoint();
            if (scalar(bytes[at])) return out.append(bytes[at..][0..sizeAt(bytes, at)]);
            const object = bytes[at] == @intFromEnum(Tag.object);
            const header = try beginContainer(out, object);
            var written: usize = 0;
            var members = Members.init(bytes, at);
            while (members.next()) |member| {
                if (bytes[member.value] == @intFromEnum(Tag.null_value) and (object or arrays)) continue;
                if (object) try writeKey(out, member.key);
                try stripNulls(bytes, member.value, arrays, out, control);
                written += 1;
            }
            try endContainer(out, header, written);
        }

        fn newline(out: *Text, level: usize) Error!void {
            try out.byte('\n');
            for (0..level * 4) |_| try out.byte(' ');
        }

        /// jsonb_pretty (JsonbToCStringIndent): four spaces per level, one
        /// member per line, `"key": value`, empty containers as `[\n]`.
        pub fn pretty(bytes: []const u8, at: usize, out: *Text, level: usize, leading: bool, control: ?*types.ExecutionControl) Error!void {
            if (control) |c| try c.checkpoint();
            if (scalar(bytes[at])) return render(bytes, at, out);
            const object = bytes[at] == @intFromEnum(Tag.object);
            if (leading) try newline(out, level);
            try out.byte(if (object) '{' else '[');
            var members = Members.init(bytes, at);
            var first = true;
            while (members.next()) |member| {
                if (!first) try out.byte(',');
                first = false;
                const nested = !scalar(bytes[member.value]);
                if (object) {
                    try newline(out, level + 1);
                    try escaped(out, member.key);
                    try out.append(": ");
                    if (nested) try pretty(bytes, member.value, out, level + 1, false, control) else try render(bytes, member.value, out);
                } else if (nested) {
                    try pretty(bytes, member.value, out, level + 1, true, control);
                } else {
                    try newline(out, level + 1);
                    try render(bytes, member.value, out);
                }
            }
            try newline(out, level);
            try out.byte(if (object) '}' else ']');
        }
    };
}
