//! Relation settings kept with a table's storage parameters (tableddl
//! lane): the bytes of Database.rel_options hold PostgreSQL's reloptions as
//! "name=value" items, each ended by a zero byte. Settings pg_class and
//! pg_attribute show elsewhere ride in the same list as internal items
//! whose first byte is below a space, so they are durable through the same
//! change-log op (table_options) and never show in reloptions:
//!
//!   "\x01p=u"           relpersistence 'u' (ALTER TABLE SET UNLOGGED)
//!   "\x01r=f"           relreplident (d default when absent, f, n, i)
//!   "\x01i=<oid>"       the REPLICA IDENTITY USING INDEX index
//!   "\x01c=<oid>"       the CLUSTER ON index (indisclustered)
//!   "\x01a=<oid>"       the table access method (pg_class.relam)
//!   "\x01s=<n>,<l>,<i>"  siglen <l> of key element n of the index named <i>
//!                       (its operator class's option)
//!   "\x02<n>:<option>"  attoptions item "<option>" of column number n
//!   "\x03<n>:s=<c>"     attstorage of column n (p, e, m, x)
//!   "\x03<n>:c=<c>"     attcompression of column n (p pglz, l lz4)
//!   "\x03<n>:t=<v>"     attstattarget of column n
//!   "\x01f=<oid>"       a foreign table's server
//!   "\x01n=<number>"    the file number of rows ALTER TABLE rewrote
//!                       (pg_class.relfilenode; the OID when absent)
//!   "\x04<name>=<v>"    an option of a foreign table (ftoptions)
//!   "\x05<oid>:<n>=<v>"  attstattarget of column n of the table's index <oid>
//!
//! Every function works on caller storage; nothing allocates.
const std = @import("std");
const types = @import("types.sig");
const Error = types.Error;

pub const persistence_key = "\x01p";
pub const replica_key = "\x01r";
pub const replica_index_key = "\x01i";
pub const cluster_key = "\x01c";
/// "\x01o=<oid>": the composite type of a typed table (pg_class.reloftype).
pub const of_type_key = "\x01o";
/// "\x01a=<oid>": a table's or materialized view's access method other
/// than heap (pg_class.relam; CREATE ... USING, round 14). The binder puts
/// the method's name there; the Database replaces it with the OID.
pub const access_method_key = "\x01a";
/// "\x01A=<name>": the USING name from the binder, until the Database
/// resolves it into access_method_key (never stored).
pub const access_method_name_key = "\x01A";

/// "\x01f=<oid>": a foreign table's server (pg_foreign_table.ftserver).
pub const foreign_server_key = "\x01f";
/// "\x01n=<number>": pg_class.relfilenode after ALTER TABLE rewrote the
/// table's rows (RelationSetNewRelfilenumber); absent: the table's OID.
pub const file_number_key = "\x01n";
/// "\x04<name>=<value>": an option of a foreign table (ftoptions).
pub const foreign_option_key = "\x04";

/// "\x01s=<n>,<siglen>,<index>": key element n of index <index> has its
/// operator class's siglen option (tsvector_ops, gist_trgm_ops).
pub const opclass_option_key = "\x01s";

pub const OpclassOption = struct { element: usize, siglen: []const u8, index: []const u8 };

pub fn opclassOption(item: []const u8) ?OpclassOption {
    if (!keyIs(opclass_option_key, item)) return null;
    const rest = item[opclass_option_key.len + 1 ..];
    const first = std.mem.indexOfScalar(u8, rest, ',') orelse return null;
    const second = std.mem.indexOfScalarPos(u8, rest, first + 1, ',') orelse return null;
    return .{
        .element = std.fmt.parseInt(usize, rest[0..first], 10) catch return null,
        .siglen = rest[first + 1 .. second],
        .index = rest[second + 1 ..],
    };
}

/// The siglen of key element `element` (from 1) of index `index`.
pub fn indexSiglen(bytes: []const u8, index: []const u8, element: usize) ?[]const u8 {
    var items: Items = .{ .bytes = bytes };
    while (items.next()) |item| {
        const option = opclassOption(item) orelse continue;
        if (option.element == element and types.same(option.index, index)) return option.siglen;
    }
    return null;
}

/// An internal item (not part of reloptions).
pub fn internal(item: []const u8) bool {
    return item.len != 0 and item[0] < ' ';
}

/// Items of a zero-terminated list.
pub const Items = struct {
    bytes: []const u8,
    at: usize = 0,

    pub fn next(self: *Items) ?[]const u8 {
        if (self.at >= self.bytes.len) return null;
        const end = std.mem.indexOfScalarPos(u8, self.bytes, self.at, 0) orelse self.bytes.len;
        const item = self.bytes[self.at..end];
        self.at = end + 1;
        return item;
    }
};

/// The value of the item `key=value` (key compared exactly).
pub fn find(bytes: []const u8, key: []const u8) ?[]const u8 {
    var items: Items = .{ .bytes = bytes };
    while (items.next()) |item| {
        if (item.len > key.len and std.mem.startsWith(u8, item, key) and item[key.len] == '=') return item[key.len + 1 ..];
    }
    return null;
}

/// Public reloptions items.
pub fn publicCount(bytes: []const u8) usize {
    var count: usize = 0;
    var items: Items = .{ .bytes = bytes };
    while (items.next()) |item| count += @intFromBool(!internal(item));
    return count;
}

/// A list being rebuilt in `out` (capacity `out.len`).
pub const Builder = struct {
    out: []u8,
    len: usize = 0,

    pub fn add(self: *Builder, parts: []const []const u8) Error!void {
        var need: usize = 1;
        for (parts) |part| need += part.len;
        if (self.len + need > self.out.len) return error.ProgramLimitExceeded;
        for (parts) |part| {
            @memcpy(self.out[self.len..][0..part.len], part);
            self.len += part.len;
        }
        self.out[self.len] = 0;
        self.len += 1;
    }

    pub fn slice(self: *const Builder) []const u8 {
        return self.out[0..self.len];
    }
};

/// `bytes` with every item for which `drop(item)` holds removed, into `out`.
pub fn filter(bytes: []const u8, out: *Builder, context: anytype, comptime drop: fn (@TypeOf(context), []const u8) bool) Error!void {
    var items: Items = .{ .bytes = bytes };
    while (items.next()) |item| {
        if (drop(context, item)) continue;
        try out.add(&.{item});
    }
}

fn keyIs(key: []const u8, item: []const u8) bool {
    return item.len > key.len and std.mem.startsWith(u8, item, key) and item[key.len] == '=';
}

/// `bytes` with the item `key` replaced by `key=value` (null: removed),
/// in place at its position or appended.
pub fn put(bytes: []const u8, key: []const u8, value: ?[]const u8, out: *Builder) Error!void {
    var placed = false;
    var items: Items = .{ .bytes = bytes };
    while (items.next()) |item| {
        if (keyIs(key, item)) {
            if (value) |text| if (!placed) {
                try out.add(&.{ key, "=", text });
                placed = true;
            };
            continue;
        }
        try out.add(&.{item});
    }
    if (!placed) if (value) |text| try out.add(&.{ key, "=", text });
}

/// The column part key "\x02<n>:" / "\x03<n>:" of column number `attnum`.
pub fn columnPrefix(buffer: *[16]u8, tag: u8, attnum: usize) []const u8 {
    buffer[0] = tag;
    const digits = std.fmt.bufPrint(buffer[1..], "{d}:", .{attnum}) catch unreachable;
    return buffer[0 .. 1 + digits.len];
}

const index_statistics_tag = 5;

/// The key of the statistics target of column `attnum` of index `oid`.
fn indexStatisticsKey(buffer: *[24]u8, oid: u32, attnum: usize) []const u8 {
    buffer[0] = index_statistics_tag;
    return buffer[0 .. 1 + (std.fmt.bufPrint(buffer[1..], "{d}:{d}", .{ oid, attnum }) catch unreachable).len];
}

/// attstattarget of column `attnum` (from 1) of index `oid`.
pub fn indexStatistics(bytes: []const u8, oid: u32, attnum: usize) ?i64 {
    if (bytes.len == 0) return null;
    var buffer: [24]u8 = undefined;
    const value = find(bytes, indexStatisticsKey(&buffer, oid, attnum)) orelse return null;
    return std.fmt.parseInt(i64, value, 10) catch null;
}

/// Puts (or removes) an index column's statistics target; the targets of
/// indexes not in `live` go.
pub fn putIndexStatistics(bytes: []const u8, oid: u32, attnum: usize, value: ?[]const u8, live: []const u32, out: *Builder) Error!void {
    var buffer: [24]u8 = undefined;
    const key = indexStatisticsKey(&buffer, oid, attnum);
    var items: Items = .{ .bytes = bytes };
    while (items.next()) |item| {
        if (item.len != 0 and item[0] == index_statistics_tag) {
            if (keyIs(key, item)) continue;
            const colon = std.mem.indexOfScalar(u8, item, ':') orelse continue;
            const other = std.fmt.parseInt(u32, item[1..colon], 10) catch continue;
            if (std.mem.indexOfScalar(u32, live, other) == null) continue;
        }
        try out.add(&.{item});
    }
    if (value) |text| try out.add(&.{ key, "=", text });
}

/// The attoptions items of column `attnum` ("name=value"), in order.
pub const ColumnOptions = struct {
    items: Items,
    prefix_buffer: [16]u8 = undefined,
    prefix_len: usize = 0,

    pub fn init(bytes: []const u8, attnum: usize) ColumnOptions {
        var out: ColumnOptions = .{ .items = .{ .bytes = bytes } };
        out.prefix_len = columnPrefix(&out.prefix_buffer, 2, attnum).len;
        return out;
    }

    pub fn next(self: *ColumnOptions) ?[]const u8 {
        const prefix = self.prefix_buffer[0..self.prefix_len];
        while (self.items.next()) |item| {
            if (std.mem.startsWith(u8, item, prefix)) return item[prefix.len..];
        }
        return null;
    }
};

/// The internal column setting `which` (s, c, t) of column `attnum`.
pub fn columnSetting(bytes: []const u8, attnum: usize, which: u8) ?[]const u8 {
    var buffer: [16]u8 = undefined;
    const prefix = columnPrefix(&buffer, 3, attnum);
    var key: [18]u8 = undefined;
    @memcpy(key[0..prefix.len], prefix);
    key[prefix.len] = which;
    return find(bytes, key[0 .. prefix.len + 1]);
}

/// Puts (or removes) the column setting `which` of column `attnum`.
pub fn putColumnSetting(bytes: []const u8, attnum: usize, which: u8, value: ?[]const u8, out: *Builder) Error!void {
    var buffer: [16]u8 = undefined;
    const prefix = columnPrefix(&buffer, 3, attnum);
    var key: [18]u8 = undefined;
    @memcpy(key[0..prefix.len], prefix);
    key[prefix.len] = which;
    return put(bytes, key[0 .. prefix.len + 1], value, out);
}

/// Puts (or removes) the attoptions item `name` of column `attnum`.
pub fn putColumnOption(bytes: []const u8, attnum: usize, name: []const u8, value: ?[]const u8, out: *Builder) Error!void {
    var buffer: [16]u8 = undefined;
    const prefix = columnPrefix(&buffer, 2, attnum);
    var key: [80]u8 = undefined;
    if (prefix.len + name.len > key.len) return error.ProgramLimitExceeded;
    @memcpy(key[0..prefix.len], prefix);
    @memcpy(key[prefix.len..][0..name.len], name);
    return put(bytes, key[0 .. prefix.len + name.len], value, out);
}

/// The settings of a column dropped or moved: every column item of the
/// columns after `attnum` shifts down by one, `attnum`'s go.
pub fn dropColumn(bytes: []const u8, attnum: usize, out: *Builder) Error!void {
    var items: Items = .{ .bytes = bytes };
    while (items.next()) |item| {
        if (item.len < 3 or (item[0] != 2 and item[0] != 3)) {
            try out.add(&.{item});
            continue;
        }
        const colon = std.mem.indexOfScalar(u8, item, ':') orelse continue;
        const number = std.fmt.parseInt(usize, item[1..colon], 10) catch continue;
        if (number == attnum) continue;
        if (number < attnum) {
            try out.add(&.{item});
            continue;
        }
        var buffer: [16]u8 = undefined;
        const prefix = columnPrefix(&buffer, item[0], number - 1);
        try out.add(&.{ prefix, item[colon + 1 ..] });
    }
}

/// The column items of a table whose columns were rearranged by an ALTER:
/// new column `p` came from old column `sources[p]` (none past the old
/// columns: an added column). Items of columns that went are dropped.
pub fn remapColumns(bytes: []const u8, sources: anytype, old_count: usize, out: *Builder) Error!void {
    var items: Items = .{ .bytes = bytes };
    while (items.next()) |item| {
        if (item.len < 3 or (item[0] != 2 and item[0] != 3)) {
            try out.add(&.{item});
            continue;
        }
        const colon = std.mem.indexOfScalar(u8, item, ':') orelse continue;
        const number = std.fmt.parseInt(usize, item[1..colon], 10) catch continue;
        const position = for (sources, 0..) |source, at| {
            if (source < old_count and source + 1 == number) break at;
        } else continue;
        var buffer: [16]u8 = undefined;
        const prefix = columnPrefix(&buffer, item[0], position + 1);
        try out.add(&.{ prefix, item[colon + 1 ..] });
    }
}

test "index statistics targets" {
    var storage: [120]u8 = undefined;
    var first: Builder = .{ .out = &storage };
    try putIndexStatistics("fillfactor=50\x00\x059:1=7\x00", 12, 2, "1000", &.{12}, &first);
    try std.testing.expectEqualStrings("fillfactor=50\x00\x0512:2=1000\x00", first.slice());
    try std.testing.expectEqual(@as(?i64, 1000), indexStatistics(first.slice(), 12, 2));
    try std.testing.expectEqual(@as(?i64, null), indexStatistics(first.slice(), 12, 1));
    try std.testing.expectEqual(@as(usize, 1), publicCount(first.slice()));
}

test "relation settings round trip" {
    var storage: [120]u8 = undefined;
    var first: Builder = .{ .out = &storage };
    try put("fillfactor=50\x00", persistence_key, "u", &first);
    try std.testing.expectEqualStrings("u", find(first.slice(), persistence_key).?);
    try std.testing.expectEqual(@as(usize, 1), publicCount(first.slice()));
    var second_storage: [120]u8 = undefined;
    var second: Builder = .{ .out = &second_storage };
    try putColumnOption(first.slice(), 2, "n_distinct", "5", &second);
    var options = ColumnOptions.init(second.slice(), 2);
    try std.testing.expectEqualStrings("n_distinct=5", options.next().?);
    try std.testing.expect(options.next() == null);
}
