//! The dropped columns of a table (docs/SQL_COLUMN_NUMBERS.md): the numbers
//! that pg_attribute keeps after DROP COLUMN, with what RemoveAttributeById
//! leaves in the row. Kept as the table's definition text (S.Table.query, a
//! view's query): items ascending by number, decimal fields, each item ended
//! by ';'. A table that never dropped a column has no text.
//!
//! Every function works on caller storage; nothing allocates.
const std = @import("std");
const Error = @import("types.sig").Error;

/// MaxHeapAttributeNumber: columns of one table, dropped ones included.
pub const maximum: usize = 1600;

pub const Dropped = struct {
    number: u16,
    len: i16,
    alignment: u8,
    storage: u8,
    typmod: i32,
    collation: u32,
    local: bool,
    inherited_count: u16,
};

/// The items of a list that validate() accepted.
pub const Items = struct {
    text: []const u8,
    at: usize = 0,

    pub fn next(self: *Items) ?Dropped {
        return self.read() catch null;
    }

    fn field(self: *Items, comptime T: type, end: u8) error{Invalid}!T {
        const stop = std.mem.indexOfScalarPos(u8, self.text, self.at, end) orelse return error.Invalid;
        const digits = self.text[self.at..stop];
        for (digits, 0..) |byte, index| if ((byte < '0' or byte > '9') and !(index == 0 and byte == '-')) return error.Invalid;
        self.at = stop + 1;
        return std.fmt.parseInt(T, digits, 10) catch error.Invalid;
    }

    fn read(self: *Items) error{Invalid}!?Dropped {
        if (self.at >= self.text.len) return null;
        return .{
            .number = try self.field(u16, ','),
            .len = try self.field(i16, ','),
            .alignment = try self.field(u8, ','),
            .storage = try self.field(u8, ','),
            .typmod = try self.field(i32, ','),
            .collation = try self.field(u32, ','),
            .local = try self.field(u1, ',') == 1,
            .inherited_count = try self.field(u16, ';'),
        };
    }
};

/// Whether `text` is a list for a table of `columns` columns.
pub fn validate(text: []const u8, columns: usize) bool {
    var items: Items = .{ .text = text };
    var previous: usize = 0;
    var dropped: usize = 0;
    while (items.read() catch return false) |item| {
        if (item.number <= previous) return false;
        previous = item.number;
        dropped += 1;
    }
    return previous <= columns + dropped and columns + dropped <= maximum;
}

pub fn count(text: []const u8) usize {
    return std.mem.countScalar(u8, text, ';');
}

/// The number of the column at `position` (from 0).
pub fn numberAt(text: []const u8, position: usize) usize {
    var number = position + 1;
    var items: Items = .{ .text = text };
    while (items.next()) |item| {
        if (item.number > number) break;
        number += 1;
    }
    return number;
}

/// The position of column `number`; null for a dropped one (the caller
/// checks the upper end).
pub fn positionOf(text: []const u8, number: usize) ?usize {
    if (number == 0) return null;
    var before: usize = 0;
    var items: Items = .{ .text = text };
    while (items.next()) |item| {
        if (item.number == number) return null;
        if (item.number > number) break;
        before += 1;
    }
    return number - 1 - before;
}

/// The dropped column `number`, if it is one.
pub fn find(text: []const u8, number: usize) ?Dropped {
    var items: Items = .{ .text = text };
    while (items.next()) |item| if (item.number == number) return item;
    return null;
}

/// A list being written in `out`.
pub const Builder = struct {
    out: []u8,
    len: usize = 0,

    pub fn add(self: *Builder, item: Dropped) Error!void {
        const text = std.fmt.bufPrint(self.out[self.len..], "{d},{d},{d},{d},{d},{d},{d},{d};", .{
            item.number, item.len, item.alignment, item.storage, item.typmod, item.collation, @intFromBool(item.local), item.inherited_count,
        }) catch return error.ProgramLimitExceeded;
        self.len += text.len;
    }
};

pub const name_bytes = 40;

/// The name pg_attribute shows for the dropped column `number`.
pub fn name(number: usize, out: *[name_bytes]u8) []const u8 {
    return std.fmt.bufPrint(out, "........pg.dropped.{d}........", .{number}) catch unreachable;
}

/// The number in such a name.
pub fn numberNamed(text: []const u8) ?usize {
    const prefix = "........pg.dropped.";
    const suffix = "........";
    if (text.len <= prefix.len + suffix.len or !std.mem.startsWith(u8, text, prefix) or !std.mem.endsWith(u8, text, suffix)) return null;
    return std.fmt.parseInt(u16, text[prefix.len .. text.len - suffix.len], 10) catch null;
}

test "numbers around dropped columns" {
    var storage: [200]u8 = undefined;
    var list: Builder = .{ .out = &storage };
    const item: Dropped = .{ .number = 1, .len = -1, .alignment = 'i', .storage = 'x', .typmod = -1, .collation = 100, .local = true, .inherited_count = 0 };
    for ([_]u16{ 1, 2, 4 }) |number| {
        var next = item;
        next.number = number;
        try list.add(next);
    }
    const text = storage[0..list.len];
    try std.testing.expect(validate(text, 1));
    try std.testing.expect(!validate(text, 0));
    try std.testing.expectEqual(@as(usize, 3), numberAt(text, 0));
    try std.testing.expectEqual(@as(usize, 5), numberAt(text, 1));
    try std.testing.expectEqual(@as(?usize, 0), positionOf(text, 3));
    try std.testing.expectEqual(@as(?usize, null), positionOf(text, 4));
    try std.testing.expectEqual(@as(?usize, 1), positionOf(text, 5));
    try std.testing.expectEqual(item, find(text, 1).?);
    var buffer: [name_bytes]u8 = undefined;
    try std.testing.expectEqual(@as(?usize, 12), numberNamed(name(12, &buffer)));
}
