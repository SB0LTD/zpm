//! Qualified-name and OID texts of the reg* input functions, as
//! PostgreSQL 18.7 reads them (regproc.c, varlena.c).
//!
//! `split` is stringToQualifiedNameList: SplitIdentifierString with a '.'
//! separator. An unquoted name runs to a dot or whitespace and is
//! downcased (ASCII); a double-quoted name keeps its case, `""` inside it
//! is one quote and it may be empty; whitespace may surround the dots;
//! every name is truncated to NAMEDATALEN - 1 bytes on a character
//! boundary. Mismatched quotes, an empty unquoted name, bytes after a name
//! that are not a dot, or a text with no name at all are `invalid name
//! syntax` (error.InvalidName).
//!
//! `dashOrOid` is parseDashOrOid: `-` is OID 0 and a text of digits is
//! read by oidin (strtoul base 0: a leading 0 reads octal).
const types = @import("types.sig");

/// One name of a qualified name (NAMEDATALEN - 1 bytes at most).
pub const Name = struct {
    bytes: [types.pg_name_bytes]u8 = undefined,
    len: usize = 0,

    pub fn slice(self: *const Name) []const u8 {
        return self.bytes[0..self.len];
    }

    fn push(self: *Name, byte: u8) void {
        if (self.len == self.bytes.len) return;
        self.bytes[self.len] = byte;
        self.len += 1;
    }

    /// truncate_identifier: a name of NAMEDATALEN bytes or more keeps its
    /// longest prefix of whole characters within NAMEDATALEN - 1 bytes.
    fn finish(self: *Name) void {
        if (self.len < self.bytes.len) return;
        var end: usize = self.bytes.len - 1;
        while (end != 0 and self.bytes[end] & 0xc0 == 0x80) end -= 1;
        self.len = end;
    }
};

/// scanner_isspace.
fn space(byte: u8) bool {
    return switch (byte) {
        ' ', '\t', '\n', '\r', 0x0b, 0x0c => true,
        else => false,
    };
}

/// The names of a qualified-name text, one at a time.
pub const Names = struct {
    text: []const u8,
    at: usize = 0,
    started: bool = false,
    done: bool = false,

    /// The next name; null after the last one.
    pub fn next(self: *Names) error{InvalidName}!?Name {
        if (self.done) return null;
        const text = self.text;
        if (!self.started) {
            self.started = true;
            while (self.at < text.len and space(text[self.at])) self.at += 1;
            // stringToQualifiedNameList: no names is invalid.
            if (self.at == text.len) return error.InvalidName;
        }
        var name: Name = .{};
        if (self.at < text.len and text[self.at] == '"') {
            self.at += 1;
            while (true) {
                if (self.at == text.len) return error.InvalidName;
                const byte = text[self.at];
                self.at += 1;
                if (byte == '"') {
                    if (self.at == text.len or text[self.at] != '"') break;
                    self.at += 1;
                }
                name.push(byte);
            }
        } else {
            const start = self.at;
            while (self.at < text.len and text[self.at] != '.' and !space(text[self.at])) : (self.at += 1) name.push(types.lower(text[self.at]));
            if (self.at == start) return error.InvalidName;
        }
        name.finish();
        while (self.at < text.len and space(text[self.at])) self.at += 1;
        if (self.at == text.len) {
            self.done = true;
        } else if (text[self.at] == '.') {
            self.at += 1;
            while (self.at < text.len and space(text[self.at])) self.at += 1;
        } else return error.InvalidName;
        return name;
    }
};

/// Validates the whole text, writes its first `out.len` names to `out` and
/// returns how many names it has.
pub fn split(text: []const u8, out: []Name) error{InvalidName}!usize {
    var names: Names = .{ .text = text };
    var count: usize = 0;
    while (try names.next()) |name| {
        if (count < out.len) out[count] = name;
        count += 1;
    }
    return count;
}

/// NameListToString of a text `split` accepted: its names joined by dots,
/// cut to `out`.
pub fn join(text: []const u8, out: []u8) usize {
    var names: Names = .{ .text = text };
    var used: usize = 0;
    var first = true;
    while (names.next() catch null) |name| {
        if (!first and used < out.len) {
            out[used] = '.';
            used += 1;
        }
        first = false;
        const room = @min(name.len, out.len - used);
        @memcpy(out[used..][0..room], name.slice()[0..room]);
        used += room;
    }
    return used;
}

/// parseDashOrOid's reading of a reg* input text.
pub const DashOrOid = union(enum) {
    /// Not `-` and not all digits: a name.
    name,
    oid: u32,
    /// oidin's `invalid input syntax for type oid` (an octal text with 8 or 9).
    invalid,
    /// oidin's `value "x" is out of range for type oid`.
    out_of_range,
};

pub fn dashOrOid(text: []const u8) DashOrOid {
    if (text.len == 1 and text[0] == '-') return .{ .oid = 0 };
    if (text.len == 0) return .name;
    for (text) |byte| if (byte < '0' or byte > '9') return .name;
    // strtoul base 0: a leading 0 reads octal; it stops at a digit the
    // base does not have, and the bytes after it are invalid syntax
    // unless the value overflowed first (ERANGE is checked before them).
    const base: u64 = if (text.len > 1 and text[0] == '0') 8 else 10;
    var value: u64 = 0;
    var overflow = false;
    var at: usize = 0;
    while (at < text.len) : (at += 1) {
        const digit: u64 = text[at] - '0';
        if (digit >= base) break;
        if (!overflow) {
            const shifted = @mulWithOverflow(value, base);
            const added = @addWithOverflow(shifted[0], digit);
            if (shifted[1] != 0 or added[1] != 0) overflow = true else value = added[0];
        }
    }
    if (overflow) return .out_of_range;
    if (at != text.len) return .invalid;
    if (value <= 0xffff_ffff) return .{ .oid = @intCast(value) };
    // uint32in_subr accepts an unsigned long that is a sign-extended
    // 32-bit value (a negative OID written as its 64-bit unsigned value).
    if (value >= 0xffff_ffff_8000_0000) return .{ .oid = @truncate(value) };
    return .out_of_range;
}
