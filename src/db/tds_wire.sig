//! TDS wire primitives shared by the codec's files: little-endian fields,
//! UTF-16, SQL word helpers, the bounded packet reader and the packetizing
//! writer. No allocation; every buffer belongs to the caller.
//! Source: Microsoft [MS-TDS], sections 2.2.3-2.2.7.

/// WouldBlock never leaves Session.handle(); it becomes Reply.blocked.
pub const Error = error{ BufferTooSmall, MalformedPacket, RequestTooLarge, InvalidSequence, InvalidState, InvalidUnicode, UnsupportedValue, UnsupportedRpc, WouldBlock };

/// SQL_Latin1_General_CP1_CI_AS: LCID 0x0409, flags, version, sort id 52.
pub const collation = [5]u8{ 9, 4, 0xd0, 0, 0x34 };

pub fn le(source: []const u8) u64 {
    var value: u64 = 0;
    for (source, 0..) |byte, index| value |= @as(u64, byte) << @intCast(index * 8);
    return value;
}

pub fn be16(source: []const u8) usize {
    return @as(usize, source[0]) * 256 + source[1];
}

pub fn utf8Next(source: []const u8, position: *usize) Error!u21 {
    if (position.* >= source.len) return error.InvalidUnicode;
    const first = source[position.*];
    position.* += 1;
    if (first < 0x80) return first;
    const count: usize = if (first >= 0xc2 and first <= 0xdf) 1 else if (first >= 0xe0 and first <= 0xef) 2 else if (first >= 0xf0 and first <= 0xf4) 3 else return error.InvalidUnicode;
    if (count > source.len - position.*) return error.InvalidUnicode;
    var point: u21 = first & (if (count == 1) @as(u8, 0x1f) else if (count == 2) @as(u8, 0x0f) else @as(u8, 7));
    for (0..count) |_| {
        const byte = source[position.*];
        position.* += 1;
        if (byte & 0xc0 != 0x80) return error.InvalidUnicode;
        point = (point << 6) | (byte & 0x3f);
    }
    if ((count == 1 and point < 0x80) or (count == 2 and point < 0x800) or
        (count == 3 and point < 0x10000) or (point >= 0xd800 and point <= 0xdfff) or point > 0x10ffff)
        return error.InvalidUnicode;
    return point;
}

pub fn utf16Length(source: []const u8) Error!usize {
    var position: usize = 0;
    var count: usize = 0;
    while (position < source.len) {
        const point = try utf8Next(source, &position);
        count += if (point < 0x10000) @as(usize, 1) else 2;
    }
    return count;
}

pub fn fromUtf16(source: []const u8, target: []u8) Error![]const u8 {
    if (source.len % 2 != 0) return error.InvalidUnicode;
    var position: usize = 0;
    var written: usize = 0;
    while (position < source.len) {
        var point: u21 = @intCast(le(source[position..][0..2]));
        position += 2;
        if (point >= 0xd800 and point <= 0xdbff) {
            if (position == source.len) return error.InvalidUnicode;
            const low: u21 = @intCast(le(source[position..][0..2]));
            position += 2;
            if (low < 0xdc00 or low > 0xdfff) return error.InvalidUnicode;
            point = 0x10000 + ((point - 0xd800) << 10) + low - 0xdc00;
        } else if (point >= 0xdc00 and point <= 0xdfff) return error.InvalidUnicode;
        const count: usize = if (point < 0x80) 1 else if (point < 0x800) 2 else if (point < 0x10000) 3 else 4;
        if (count > target.len - written) return error.RequestTooLarge;
        switch (count) {
            1 => target[written] = @intCast(point),
            2 => {
                target[written] = 0xc0 | @as(u8, @intCast(point >> 6));
                target[written + 1] = 0x80 | @as(u8, @intCast(point & 0x3f));
            },
            3 => {
                target[written] = 0xe0 | @as(u8, @intCast(point >> 12));
                target[written + 1] = 0x80 | @as(u8, @intCast((point >> 6) & 0x3f));
                target[written + 2] = 0x80 | @as(u8, @intCast(point & 0x3f));
            },
            else => {
                target[written] = 0xf0 | @as(u8, @intCast(point >> 18));
                target[written + 1] = 0x80 | @as(u8, @intCast((point >> 12) & 0x3f));
                target[written + 2] = 0x80 | @as(u8, @intCast((point >> 6) & 0x3f));
                target[written + 3] = 0x80 | @as(u8, @intCast(point & 0x3f));
            },
        }
        written += count;
    }
    return target[0..written];
}

pub fn unicodeEqual(source: []const u8, text: []const u8) bool {
    if (source.len != text.len * 2) return false;
    for (text, 0..) |byte, index| if (source[index * 2] != byte or source[index * 2 + 1] != 0) return false;
    return true;
}

pub fn lower(value: u8) u8 {
    return if (value >= 'A' and value <= 'Z') value + 32 else value;
}

pub fn equal(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (lower(x) != lower(y)) return false;
    return true;
}

pub fn nameByte(value: u8) bool {
    return (value >= 'a' and value <= 'z') or (value >= 'A' and value <= 'Z') or (value >= '0' and value <= '9') or value == '_';
}

/// A byte that can continue a word, number, string or quoted identifier.
pub fn tokenByte(value: u8) bool {
    return nameByte(value) or value == '$' or value == '.' or value == '\'' or value == '"' or value >= 0x80;
}

/// Whether `a` directly followed by `b` could lex as one token (a word, a
/// number, `''` or `""`) or open a comment (`--`, `/*`).
pub fn joins(a: u8, b: u8) bool {
    return (tokenByte(a) and tokenByte(b)) or (a == '-' and b == '-') or (a == '/' and b == '*');
}

pub fn whitespace(value: u8) bool {
    return value == ' ' or value == '\t' or value == '\r' or value == '\n';
}

pub fn trimSpace(source: []const u8) []const u8 {
    var first: usize = 0;
    while (first < source.len and whitespace(source[first])) first += 1;
    var last = source.len;
    while (last > first and whitespace(source[last - 1])) last -= 1;
    return source[first..last];
}

pub fn takeBatchWord(source: []const u8, word: []const u8) ?[]const u8 {
    if (source.len < word.len or !equal(source[0..word.len], word)) return null;
    if (source.len > word.len and nameByte(source[word.len])) return null;
    return trimSpace(source[word.len..]);
}

pub const Cursor = struct {
    source: []const u8,
    position: usize = 0,
    pub fn take(self: *Cursor, count: usize) Error![]const u8 {
        if (count > self.source.len - self.position) return error.MalformedPacket;
        const result = self.source[self.position..][0..count];
        self.position += count;
        return result;
    }
    pub fn number(self: *Cursor, count: usize) Error!u64 {
        return le(try self.take(count));
    }
};

pub const Writer = struct {
    out: []u8,
    packet_size: usize = 4096,
    pos: usize = 0,
    start: usize = 0,
    packet_id: u8 = 1,

    pub fn open(self: *Writer) Error!void {
        if (self.out.len - self.pos < 8) return error.BufferTooSmall;
        self.start = self.pos;
        @memset(self.out[self.pos..][0..8], 0);
        self.out[self.pos] = 4; // server reply
        self.out[self.pos + 6] = self.packet_id;
        self.packet_id +%= 1;
        self.pos += 8;
    }

    pub fn seal(self: *Writer, final: bool) void {
        const count = self.pos - self.start;
        self.out[self.start + 1] = if (final) 1 else 0;
        self.out[self.start + 2] = @intCast(count >> 8);
        self.out[self.start + 3] = @truncate(count);
    }

    pub fn byte(self: *Writer, value: u8) Error!void {
        if (self.pos - self.start == self.packet_size) {
            self.seal(false);
            try self.open();
        }
        if (self.pos == self.out.len) return error.BufferTooSmall;
        self.out[self.pos] = value;
        self.pos += 1;
    }

    pub fn bytes(self: *Writer, value: []const u8) Error!void {
        for (value) |item| try self.byte(item);
    }

    pub fn number(self: *Writer, value: u64, comptime count: usize) Error!void {
        for (0..count) |index| try self.byte(@truncate(value >> @intCast(index * 8)));
    }

    pub fn big(self: *Writer, value: u32) Error!void {
        for (0..4) |index| try self.byte(@truncate(value >> @intCast((3 - index) * 8)));
    }

    pub fn unicode(self: *Writer, value: []const u8) Error!void {
        var position: usize = 0;
        while (position < value.len) {
            const point = try utf8Next(value, &position);
            if (point < 0x10000) {
                try self.number(point, 2);
            } else {
                try self.number(0xd800 + ((point - 0x10000) >> 10), 2);
                try self.number(0xdc00 + ((point - 0x10000) & 0x3ff), 2);
            }
        }
    }

    /// DONE (0xfd), DONEPROC (0xfe) or DONEINPROC (0xff). `command` is the
    /// statement's token number (CurCmd), which mssql-jdbc reads.
    pub fn doneCommand(self: *Writer, token: u8, flags: u16, command: u16, count: u64) Error!void {
        try self.byte(token);
        try self.number(flags, 2);
        try self.number(command, 2);
        try self.number(count, 8);
    }

    pub fn doneToken(self: *Writer, token: u8, flags: u16, count: u64) Error!void {
        return self.doneCommand(token, flags, 0, count);
    }

    pub fn done(self: *Writer, flags: u16, count: u64) Error!void {
        return self.doneToken(0xfd, flags, count);
    }

    /// An ERROR (0xaa) or INFO (0xab) token.
    pub fn message(self: *Writer, token: u8, code: u32, state: u8, class: u8, text: []const u8, line: u32) Error!void {
        const units = try utf16Length(text);
        if (units > 32000) return error.UnsupportedValue;
        try self.byte(token);
        try self.number(4 + 1 + 1 + 2 + units * 2 + 1 + server_name.len * 2 + 1 + 4, 2);
        try self.number(code, 4);
        try self.byte(state);
        try self.byte(class);
        try self.number(units, 2);
        try self.unicode(text);
        try self.byte(server_name.len);
        try self.unicode(server_name);
        try self.byte(0); // procedure
        try self.number(line, 4);
    }

    /// A severity 16 ERROR followed by its failed completion token.
    pub fn failureToken(self: *Writer, code: u32, text: []const u8, completion: u8) Error!void {
        try self.message(0xaa, code, 1, 16, text, 1);
        try self.doneToken(completion, done_error, 0);
    }

    pub fn failure(self: *Writer, code: u32, text: []const u8) Error!void {
        return self.failureToken(code, text, 0xfd);
    }

    /// An ENVCHANGE of two short character values (database, language,
    /// packet size).
    pub fn change(self: *Writer, kind: u8, new: []const u8, old: []const u8) Error!void {
        const new_units = try utf16Length(new);
        const old_units = try utf16Length(old);
        if (new_units > 255 or old_units > 255) return error.UnsupportedValue;
        try self.byte(0xe3);
        try self.number(3 + 2 * (new_units + old_units), 2);
        try self.byte(kind);
        try self.byte(@intCast(new_units));
        try self.unicode(new);
        try self.byte(@intCast(old_units));
        try self.unicode(old);
    }

    /// ENVCHANGE 8 (begin), 9 (commit) or 10 (rollback): a transaction
    /// descriptor begins, or the current one ends.
    pub fn transaction(self: *Writer, kind: u8, descriptor: u64) Error!void {
        try self.byte(0xe3); // ENVCHANGE
        try self.number(11, 2);
        try self.byte(kind);
        if (kind == 8) {
            try self.byte(8);
            try self.number(descriptor, 8);
            try self.byte(0);
        } else {
            try self.byte(0);
            try self.byte(8);
            try self.number(descriptor, 8);
        }
    }
};

/// The server name ERROR and INFO tokens carry.
pub const server_name = "RAMSQL";

pub const done_more: u16 = 0x01;
pub const done_error: u16 = 0x02;
pub const done_count: u16 = 0x10;
pub const done_attention: u16 = 0x20;

pub fn append(target: []u8, position: *usize, text: []const u8) Error!void {
    if (text.len > target.len - position.*) return error.RequestTooLarge;
    @memcpy(target[position.*..][0..text.len], text);
    position.* += text.len;
}

pub fn appendNumber(target: []u8, position: *usize, value: u128) Error!void {
    var scratch: [39]u8 = undefined;
    var start = scratch.len;
    var rest = value;
    while (true) {
        start -= 1;
        scratch[start] = '0' + @as(u8, @intCast(rest % 10));
        rest /= 10;
        if (rest == 0) break;
    }
    return append(target, position, scratch[start..]);
}

/// `value` in exactly `width` digits.
pub fn appendPadded(target: []u8, position: *usize, value: u64, width: usize) Error!void {
    var scratch: [20]u8 = undefined;
    if (width > scratch.len) return error.UnsupportedValue;
    var rest = value;
    for (0..width) |index| {
        scratch[width - 1 - index] = '0' + @as(u8, @intCast(rest % 10));
        rest /= 10;
    }
    if (rest != 0) return error.UnsupportedValue;
    return append(target, position, scratch[0..width]);
}

/// The end of the comment, string or quoted name that starts at `start`, or
/// `start` when none does. Null: it has
/// no end.
pub fn skipQuoted(source: []const u8, start: usize) ?usize {
    const first = source[start];
    if (first == '\'' or first == '"' or first == '[') {
        const quote: u8 = if (first == '[') ']' else first;
        var position = start + 1;
        while (position < source.len) {
            const byte_value = source[position];
            position += 1;
            if (byte_value != quote) continue;
            if (position < source.len and source[position] == quote) {
                position += 1;
                continue;
            }
            return position;
        }
        return null;
    }
    const next: u8 = if (start + 1 < source.len) source[start + 1] else 0;
    if (first == '-' and next == '-') {
        var position = start;
        while (position < source.len and source[position] != '\n') position += 1;
        return position;
    }
    if (first == '/' and next == '*') {
        var position = start + 2;
        var depth: usize = 1;
        while (position + 1 < source.len) {
            if (source[position] == '/' and source[position + 1] == '*') {
                depth += 1;
                position += 2;
            } else if (source[position] == '*' and source[position + 1] == '/') {
                depth -= 1;
                position += 2;
                if (depth == 0) return position;
            } else position += 1;
        }
        return null;
    }
    return start;
}

/// Past white space and comments.
pub fn skipBlank(source: []const u8, start: usize) usize {
    var position = start;
    while (position < source.len) {
        if (whitespace(source[position])) {
            position += 1;
            continue;
        }
        const next: u8 = if (position + 1 < source.len) source[position + 1] else 0;
        const comment = (source[position] == '-' and next == '-') or (source[position] == '/' and next == '*');
        if (!comment) return position;
        position = skipQuoted(source, position) orelse return position;
    }
    return position;
}
