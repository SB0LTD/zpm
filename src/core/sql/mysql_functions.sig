//! MySQL functions PostgreSQL has no equal of, as host functions
//! (docs/SQL_HOST_FUNCTIONS.md) that only a translated MySQL statement can
//! reach: the hook is installed for that statement alone. Names carry a
//! `mysql_` prefix, so no user function is hidden. Everything is computed
//! in the caller's scratch buffer; no allocation.
const std = @import("std");
const types = @import("types.sig");
const value_module = @import("value.sig");
const dates = @import("mysql_datetime.sig");
const model = @import("mysql_types.sig");

const HostValue = value_module.HostValue;
const HostResult = value_module.HostResult;
const HostFunction = value_module.HostFunction;
const Error = types.Error;
const Type = types.Type;

pub const variable_count = 16;
pub const variable_bytes = 128;

/// A @user variable; its value as text with the kind it was assigned.
pub const Variable = struct {
    pub const Kind = enum(u8) { null_value, integer, float, decimal, text };
    name: [64]u8 = @splat(0),
    name_len: u8 = 0,
    kind: Kind = .null_value,
    len: u16 = 0,
    value: [variable_bytes]u8 = @splat(0),

    pub fn slice(self: *const Variable) []const u8 {
        return self.value[0..self.len];
    }
};

/// The part of a MySQL session its functions read and write.
pub const State = struct {
    variables: [variable_count]Variable = @splat(.{}),
    /// LAST_INSERT_ID(expr) of the statement at hand.
    set_insert_id: ?u64 = null,
    /// Columns whose value the statement at hand brought into their type's
    /// range, for its warnings.
    clamped: [8]ColumnName = @splat(.{}),
    clamped_count: u8 = 0,

    pub const ColumnName = struct { bytes: [64]u8 = @splat(0), len: u8 = 0 };

    fn noteClamped(self: *State, column: []const u8) void {
        const name = column[0..@min(column.len, 64)];
        for (self.clamped[0..self.clamped_count]) |*known| if (std.mem.eql(u8, known.bytes[0..known.len], name)) return;
        if (self.clamped_count == self.clamped.len) return;
        const slot = &self.clamped[self.clamped_count];
        @memcpy(slot.bytes[0..name.len], name);
        slot.len = @intCast(name.len);
        self.clamped_count += 1;
    }

    pub fn find(self: *State, name: []const u8) ?*Variable {
        for (&self.variables) |*variable| {
            if (variable.name_len != 0 and std.ascii.eqlIgnoreCase(variable.name[0..variable.name_len], name)) return variable;
        }
        return null;
    }

    fn assign(self: *State, name: []const u8, value: HostValue) Error!void {
        const variable = self.find(name) orelse blk: {
            if (name.len == 0 or name.len > 64) return error.NameCapacity;
            for (&self.variables) |*free| {
                if (free.name_len != 0) continue;
                @memcpy(free.name[0..name.len], name);
                free.name_len = @intCast(name.len);
                break :blk free;
            }
            return error.ProgramLimitExceeded;
        };
        var buffer: [64]u8 = undefined;
        const text: []const u8 = switch (value) {
            .null_value => "",
            .integer => |number| std.fmt.bufPrint(&buffer, "{d}", .{number}) catch return error.TextCapacity,
            .float => |number| std.fmt.bufPrint(&buffer, "{d}", .{number}) catch return error.TextCapacity,
            .text, .bytes, .numeric => |bytes| bytes,
        };
        if (text.len > variable_bytes) return error.TextCapacity;
        @memcpy(variable.value[0..text.len], text);
        variable.len = @intCast(text.len);
        variable.kind = switch (value) {
            .null_value => .null_value,
            .integer => .integer,
            .float => .float,
            .numeric => .decimal,
            .text, .bytes => .text,
        };
    }
};

/// What the hook's `ptr` points at.
pub const Host = struct {
    state: *State,
    scratch: []u8,

    pub fn hook(self: *Host) value_module.HostFunctionHook {
        return .{ .ptr = @ptrCast(self), .resolve = &resolve, .call = &call };
    }
};

const Id = enum(u16) {
    num,
    num_strict,
    datetime,
    date,
    time,
    date_format,
    time_format,
    str_to_date,
    str_to_date_only,
    str_to_time,
    date_part,
    interval,
    time_add,
    difference,
    timediff,
    last_day,
    from_days,
    make_date,
    make_time,
    seconds_time,
    day_name,
    month_name,
    substring_index,
    substring,
    locate,
    field,
    elt,
    find_in_set,
    hex,
    unhex,
    sha1,
    sha2,
    crc32,
    ascii,
    char,
    trim,
    format,
    conv,
    ln,
    log2,
    log10,
    sqrt,
    strcmp,
    quote,
    insert,
    bit_count,
    inet_aton,
    inet_ntoa,
    json_length,
    json_type,
    json_depth,
    json_unquote,
    json_path,
    enum_index,
    bin_text,
    set_variable,
    set_insert_id,
    get_integer,
    get_float,
    get_decimal,
    get_text,
    column_type,
    default_text,
    key_part,
    foreign_part,
    distinct,
    raise,
    temporal_text,
    time_text,
    clamp,
};

const Entry = struct { name: []const u8, id: Id, result: Type, min: u8, max: u8 };

const table = [_]Entry{
    .{ .name = "mysql_num", .id = .num, .result = .float8, .min = 1, .max = 1 },
    .{ .name = "mysql_num_strict", .id = .num_strict, .result = .float8, .min = 1, .max = 1 },
    .{ .name = "mysql_datetime", .id = .datetime, .result = .timestamp, .min = 1, .max = 1 },
    .{ .name = "mysql_date", .id = .date, .result = .date, .min = 1, .max = 1 },
    .{ .name = "mysql_time", .id = .time, .result = .time, .min = 1, .max = 1 },
    .{ .name = "mysql_date_format", .id = .date_format, .result = .text, .min = 2, .max = 2 },
    .{ .name = "mysql_time_format", .id = .time_format, .result = .text, .min = 2, .max = 2 },
    .{ .name = "mysql_str_to_date", .id = .str_to_date, .result = .timestamp, .min = 2, .max = 2 },
    .{ .name = "mysql_str_to_date_only", .id = .str_to_date_only, .result = .date, .min = 2, .max = 2 },
    .{ .name = "mysql_str_to_time", .id = .str_to_time, .result = .time, .min = 2, .max = 2 },
    .{ .name = "mysql_date_part", .id = .date_part, .result = .int8, .min = 2, .max = 3 },
    .{ .name = "mysql_interval", .id = .interval, .result = .interval, .min = 2, .max = 2 },
    .{ .name = "mysql_time_add", .id = .time_add, .result = .text, .min = 3, .max = 3 },
    .{ .name = "mysql_difference", .id = .difference, .result = .int8, .min = 3, .max = 3 },
    .{ .name = "mysql_timediff", .id = .timediff, .result = .text, .min = 2, .max = 2 },
    .{ .name = "mysql_last_day", .id = .last_day, .result = .date, .min = 1, .max = 1 },
    .{ .name = "mysql_from_days", .id = .from_days, .result = .date, .min = 1, .max = 1 },
    .{ .name = "mysql_makedate", .id = .make_date, .result = .date, .min = 2, .max = 2 },
    .{ .name = "mysql_maketime", .id = .make_time, .result = .text, .min = 3, .max = 3 },
    .{ .name = "mysql_sec_to_time", .id = .seconds_time, .result = .text, .min = 1, .max = 1 },
    .{ .name = "mysql_dayname", .id = .day_name, .result = .text, .min = 1, .max = 1 },
    .{ .name = "mysql_monthname", .id = .month_name, .result = .text, .min = 1, .max = 1 },
    .{ .name = "mysql_substring_index", .id = .substring_index, .result = .text, .min = 3, .max = 3 },
    .{ .name = "mysql_substring", .id = .substring, .result = .text, .min = 2, .max = 3 },
    .{ .name = "mysql_locate", .id = .locate, .result = .int8, .min = 3, .max = 3 },
    .{ .name = "mysql_field", .id = .field, .result = .int8, .min = 2, .max = 32 },
    .{ .name = "mysql_elt", .id = .elt, .result = .text, .min = 2, .max = 32 },
    .{ .name = "mysql_find_in_set", .id = .find_in_set, .result = .int8, .min = 2, .max = 2 },
    .{ .name = "mysql_hex", .id = .hex, .result = .text, .min = 1, .max = 1 },
    .{ .name = "mysql_unhex", .id = .unhex, .result = .bytea, .min = 1, .max = 1 },
    .{ .name = "mysql_sha1", .id = .sha1, .result = .text, .min = 1, .max = 1 },
    .{ .name = "mysql_sha2", .id = .sha2, .result = .text, .min = 2, .max = 2 },
    .{ .name = "mysql_crc32", .id = .crc32, .result = .int8, .min = 1, .max = 1 },
    .{ .name = "mysql_ascii", .id = .ascii, .result = .int8, .min = 1, .max = 1 },
    .{ .name = "mysql_char", .id = .char, .result = .text, .min = 1, .max = 32 },
    .{ .name = "mysql_trim", .id = .trim, .result = .text, .min = 3, .max = 3 },
    .{ .name = "mysql_format", .id = .format, .result = .text, .min = 2, .max = 2 },
    .{ .name = "mysql_conv", .id = .conv, .result = .text, .min = 3, .max = 3 },
    .{ .name = "mysql_ln", .id = .ln, .result = .float8, .min = 1, .max = 1 },
    .{ .name = "mysql_log2", .id = .log2, .result = .float8, .min = 1, .max = 1 },
    .{ .name = "mysql_log10", .id = .log10, .result = .float8, .min = 1, .max = 1 },
    .{ .name = "mysql_sqrt", .id = .sqrt, .result = .float8, .min = 1, .max = 1 },
    .{ .name = "mysql_strcmp", .id = .strcmp, .result = .int8, .min = 2, .max = 2 },
    .{ .name = "mysql_quote", .id = .quote, .result = .text, .min = 1, .max = 1 },
    .{ .name = "mysql_insert", .id = .insert, .result = .text, .min = 4, .max = 4 },
    .{ .name = "mysql_bit_count", .id = .bit_count, .result = .int8, .min = 1, .max = 1 },
    .{ .name = "mysql_inet_aton", .id = .inet_aton, .result = .int8, .min = 1, .max = 1 },
    .{ .name = "mysql_inet_ntoa", .id = .inet_ntoa, .result = .text, .min = 1, .max = 1 },
    .{ .name = "mysql_json_length", .id = .json_length, .result = .int8, .min = 1, .max = 1 },
    .{ .name = "mysql_json_type", .id = .json_type, .result = .text, .min = 1, .max = 1 },
    .{ .name = "mysql_json_depth", .id = .json_depth, .result = .int8, .min = 1, .max = 1 },
    .{ .name = "mysql_json_unquote", .id = .json_unquote, .result = .text, .min = 1, .max = 1 },
    .{ .name = "mysql_json_path", .id = .json_path, .result = .text, .min = 1, .max = 1 },
    .{ .name = "mysql_enum_index", .id = .enum_index, .result = .int8, .min = 2, .max = 32 },
    .{ .name = "mysql_bin_text", .id = .bin_text, .result = .text, .min = 1, .max = 1 },
    .{ .name = "mysql_set_variable", .id = .set_variable, .result = .text, .min = 2, .max = 2 },
    .{ .name = "mysql_set_insert_id", .id = .set_insert_id, .result = .int8, .min = 1, .max = 1 },
    .{ .name = "mysql_get_integer", .id = .get_integer, .result = .int8, .min = 1, .max = 1 },
    .{ .name = "mysql_get_float", .id = .get_float, .result = .float8, .min = 1, .max = 1 },
    .{ .name = "mysql_get_decimal", .id = .get_decimal, .result = .numeric, .min = 1, .max = 1 },
    .{ .name = "mysql_get_text", .id = .get_text, .result = .text, .min = 1, .max = 1 },
    .{ .name = "mysql_column_type", .id = .column_type, .result = .text, .min = 3, .max = 3 },
    .{ .name = "mysql_default", .id = .default_text, .result = .text, .min = 2, .max = 2 },
    .{ .name = "mysql_key_part", .id = .key_part, .result = .text, .min = 2, .max = 2 },
    .{ .name = "mysql_foreign_part", .id = .foreign_part, .result = .text, .min = 3, .max = 3 },
    .{ .name = "mysql_distinct", .id = .distinct, .result = .text, .min = 2, .max = 2 },
    .{ .name = "mysql_raise", .id = .raise, .result = .text, .min = 1, .max = 1 },
    .{ .name = "mysql_temporal_text", .id = .temporal_text, .result = .text, .min = 2, .max = 2 },
    .{ .name = "mysql_time_text", .id = .time_text, .result = .text, .min = 1, .max = 1 },
    .{ .name = "mysql_clamp", .id = .clamp, .result = .numeric, .min = 4, .max = 4 },
};

fn resolve(ptr: *anyopaque, name: []const u8, args: usize) ?HostFunction {
    _ = ptr;
    if (name.len < 7 or !std.mem.eql(u8, name[0..6], "mysql_")) return null;
    for (&table) |*entry| {
        if (args < entry.min or args > entry.max or !std.mem.eql(u8, entry.name, name)) continue;
        return .{ .id = @intFromEnum(entry.id), .result = entry.result };
    }
    return null;
}

fn textOf(value: HostValue, buffer: []u8) []const u8 {
    return switch (value) {
        .null_value => "",
        .integer => |number| std.fmt.bufPrint(buffer, "{d}", .{number}) catch "",
        .float => |number| std.fmt.bufPrint(buffer, "{d}", .{number}) catch "",
        .text, .bytes, .numeric => |bytes| bytes,
    };
}

/// The longest numeric prefix of `text` (MySQL's string-to-number rule);
/// `whole` tells whether only blanks follow it.
pub fn numberPrefix(text_in: []const u8, whole: *bool) f64 {
    const text = std.mem.trim(u8, text_in, " \t\r\n");
    const end = prefixEnd(text);
    whole.* = end == text.len and end != 0;
    if (end == 0) return 0;
    return std.fmt.parseFloat(f64, text[0..end]) catch 0;
}

pub fn prefixEnd(text: []const u8) usize {
    var at: usize = 0;
    if (at < text.len and (text[at] == '-' or text[at] == '+')) at += 1;
    var digits: usize = 0;
    while (at < text.len and std.ascii.isDigit(text[at])) : (at += 1) digits += 1;
    if (at < text.len and text[at] == '.') {
        var probe = at + 1;
        while (probe < text.len and std.ascii.isDigit(text[probe])) : (probe += 1) digits += 1;
        if (digits != 0) at = probe;
    }
    if (digits == 0) return 0;
    if (at < text.len and (text[at] == 'e' or text[at] == 'E')) {
        var probe = at + 1;
        if (probe < text.len and (text[probe] == '-' or text[probe] == '+')) probe += 1;
        if (probe < text.len and std.ascii.isDigit(text[probe])) {
            while (probe < text.len and std.ascii.isDigit(text[probe])) probe += 1;
            at = probe;
        }
    }
    return at;
}

fn numeric(value: HostValue) f64 {
    var whole = false;
    return switch (value) {
        .null_value => 0,
        .integer => |number| @floatFromInt(number),
        .float => |number| number,
        .text, .bytes, .numeric => |text| numberPrefix(text, &whole),
    };
}

fn integer(value: HostValue) i64 {
    if (value == .integer) return value.integer;
    if (value != .float) {
        var buffer: [64]u8 = undefined;
        const text = std.mem.trim(u8, textOf(value, &buffer), " ");
        if (std.fmt.parseInt(i64, text, 10)) |number| return number else |_| {}
    }
    const number = @round(numeric(value));
    if (std.math.isNan(number)) return 0;
    if (number >= 9.2233720368547e18) return std.math.maxInt(i64);
    if (number <= -9.2233720368547e18) return std.math.minInt(i64);
    return @intFromFloat(number);
}

/// The whole number a value rounds to (half away from zero); bounded, so
/// that nothing overflows.
fn wholeNumber(value: HostValue) i128 {
    const limit: i128 = 1000000000000000000000000000000;
    const source: []const u8 = switch (value) {
        .null_value => return 0,
        .integer => |number| return number,
        .float => |number| return wholeFloat(number),
        .text, .bytes, .numeric => |bytes| std.mem.trim(u8, bytes, " "),
    };
    const negative = source.len != 0 and source[0] == '-';
    var at: usize = @intFromBool(negative);
    var total: i128 = 0;
    while (at < source.len and std.ascii.isDigit(source[at])) : (at += 1) {
        if (total < limit) total = total * 10 + (source[at] - '0');
    }
    if (at < source.len and source[at] != '.') return wholeFloat(numeric(value));
    if (at + 1 < source.len and source[at + 1] >= '5' and source[at + 1] <= '9') total += 1;
    return if (negative) -total else total;
}

fn wholeFloat(number: f64) i128 {
    if (std.math.isNan(number)) return 0;
    return @intFromFloat(@round(@min(@max(number, -1e30), 1e30)));
}

fn floatResult(out: *HostResult, value: f64) void {
    if (std.math.isFinite(value)) out.value = .{ .float = value };
}

/// UTF-8 characters of `text`.
fn characters(text: []const u8) usize {
    var count: usize = 0;
    for (text) |byte| count += @intFromBool((byte & 0xc0) != 0x80);
    return count;
}

/// The byte offset of character `index` (0-based; the end when past it).
fn offsetOf(text: []const u8, index: usize) usize {
    var seen: usize = 0;
    for (text, 0..) |byte, at| {
        if ((byte & 0xc0) == 0x80) continue;
        if (seen == index) return at;
        seen += 1;
    }
    return text.len;
}

fn hexText(bytes: []const u8, upper: bool, out: []u8) Error![]const u8 {
    if (bytes.len * 2 > out.len) return error.ProgramLimitExceeded;
    const digits: []const u8 = if (upper) "0123456789ABCDEF" else "0123456789abcdef";
    for (bytes, 0..) |byte, index| {
        out[index * 2] = digits[byte >> 4];
        out[index * 2 + 1] = digits[byte & 15];
    }
    return out[0 .. bytes.len * 2];
}

fn finish(writer: *const dates.Writer, out: *HostResult) Error!void {
    if (writer.full) return error.ProgramLimitExceeded;
    out.value = .{ .text = writer.slice() };
}

/// Every function but the ones that read NULL themselves is NULL for a
/// NULL argument.
fn readsNull(id: Id) bool {
    return switch (id) {
        .field, .elt, .set_variable, .set_insert_id, .quote, .char, .column_type => true,
        else => false,
    };
}

fn call(ptr: *anyopaque, raw_id: u16, args: []const HostValue, out: *HostResult) Error!void {
    const host: *Host = @ptrCast(@alignCast(ptr));
    const id: Id = @enumFromInt(raw_id);
    if (!readsNull(id)) for (args) |argument| if (argument == .null_value) return;
    var first_buffer: [64]u8 = undefined;
    var second_buffer: [64]u8 = undefined;
    const first = if (args.len > 0) textOf(args[0], &first_buffer) else "";
    const second = if (args.len > 1) textOf(args[1], &second_buffer) else "";
    var writer: dates.Writer = .{ .buffer = host.scratch };
    switch (id) {
        .num => {
            var whole = false;
            out.value = .{ .float = if (args[0] == .integer or args[0] == .float) numeric(args[0]) else numberPrefix(first, &whole) };
        },
        .num_strict => {
            var whole = false;
            out.value = .{ .float = numberPrefix(first, &whole) };
            if (!whole) {
                writer.text("Incorrect numeric value: '");
                writer.text(first[0..@min(first.len, 64)]);
                writer.text("'");
                out.message = writer.slice();
                return error.InvalidTextRepresentation;
            }
        },
        .datetime, .date => {
            const value = dates.parse(first) orelse return;
            if (id == .date and !value.zero()) dates.writeDate(&writer, &value) else dates.writeDateTime(&writer, &value);
            try finish(&writer, out);
        },
        .time => {
            const value = dates.parseTime(first) orelse return;
            if (value < 0 or value >= 86400000000) {
                out.message = "TIME values outside 00:00:00 to 23:59:59.999999 are not supported";
                return error.UnsupportedStatement;
            }
            dates.writeTime(&writer, value);
            try finish(&writer, out);
        },
        .date_format => {
            const value = dates.parse(first) orelse return;
            dates.format(&value, second, &writer);
            try finish(&writer, out);
        },
        .time_format => {
            const micros = dates.parseTime(first) orelse return;
            const total: i64 = @intCast(@abs(micros));
            const value: dates.DateTime = .{
                .hour = @divTrunc(total, 3600000000),
                .minute = @mod(@divTrunc(total, 60000000), 60),
                .second = @mod(@divTrunc(total, 1000000), 60),
                .micro = @mod(total, 1000000),
            };
            dates.format(&value, second, &writer);
            try finish(&writer, out);
        },
        .str_to_date, .str_to_date_only => {
            const value = dates.parseFormat(first, second) orelse return;
            if (id == .str_to_date_only and !value.zero()) dates.writeDate(&writer, &value) else dates.writeDateTime(&writer, &value);
            try finish(&writer, out);
        },
        .str_to_time => {
            const value = dates.parseFormat(first, second) orelse return;
            dates.writeTime(&writer, dates.daySeconds(&value) * 1000000 + value.micro);
            try finish(&writer, out);
        },
        .date_part => try datePart(first, second, if (args.len > 2) integer(args[2]) else 0, out),
        .interval => {
            try intervalText(first, second, &writer);
            try finish(&writer, out);
        },
        .time_add => {
            // (time, time text to add, sign)
            const base = dates.parseTime(first) orelse return;
            const step = dates.parseTime(second) orelse return;
            dates.writeTime(&writer, base + step * integer(args[2]));
            try finish(&writer, out);
        },
        .difference => {
            var third_buffer: [64]u8 = undefined;
            const from = dates.parse(second) orelse return;
            const to = dates.parse(textOf(args[2], &third_buffer)) orelse return;
            if (from.zero() or to.zero()) return;
            out.value = .{ .integer = dates.difference(first, &from, &to) orelse return error.UnsupportedStatement };
        },
        .timediff => {
            if (dates.parse(first)) |left| if (dates.parse(second)) |right| {
                if (left.has_time and right.has_time and std.mem.indexOfScalar(u8, first, '-') != null) {
                    const from = (dates.days(&right) * 86400 + dates.daySeconds(&right)) * 1000000 + right.micro;
                    const to = (dates.days(&left) * 86400 + dates.daySeconds(&left)) * 1000000 + left.micro;
                    dates.writeTime(&writer, @min(@max(to - from, -3020399000000), 3020399000000));
                    return finish(&writer, out);
                }
            };
            const left = dates.parseTime(first) orelse return;
            const right = dates.parseTime(second) orelse return;
            dates.writeTime(&writer, left - right);
            try finish(&writer, out);
        },
        .last_day => {
            var value = dates.parse(first) orelse return;
            if (value.zero()) return;
            value.day = dates.monthDays(value.year, value.month);
            dates.writeDate(&writer, &value);
            try finish(&writer, out);
        },
        .from_days => {
            const number = integer(args[0]);
            if (number < 366 or number > 3652424) return;
            const value = dates.fromDayNumber(number - 719528);
            dates.writeDate(&writer, &value);
            try finish(&writer, out);
        },
        .make_date => {
            var year = integer(args[0]);
            const position = integer(args[1]);
            if (year < 0 or year > 9999 or position < 1 or position > 4000000) return;
            if (year < 70) year += 2000 else if (year < 100) year += 1900;
            const value = dates.fromDayNumber(dates.dayNumber(year, 1, 1) + position - 1);
            if (value.year > 9999) return;
            dates.writeDate(&writer, &value);
            try finish(&writer, out);
        },
        .make_time => {
            const hours = integer(args[0]);
            const minutes = integer(args[1]);
            const seconds = numeric(args[2]);
            if (minutes < 0 or minutes > 59 or seconds < 0 or seconds >= 60) return;
            const bounded: i64 = @min(@max(hours, -838), 838);
            const rest = minutes * 60000000 + @as(i64, @intFromFloat(@round(seconds * 1000000)));
            const size: i64 = if (bounded < 0) -bounded else bounded;
            const total = size * 3600000000 + rest;
            dates.writeTime(&writer, if (hours < 0) -total else total);
            try finish(&writer, out);
        },
        .seconds_time => {
            const seconds: f64 = @min(@max(numeric(args[0]), -3020399), 3020399);
            dates.writeTime(&writer, @intFromFloat(@round(seconds * 1000000)));
            try finish(&writer, out);
        },
        .day_name => {
            const value = dates.parse(first) orelse return;
            if (value.zero()) return;
            out.value = .{ .text = dates.day_names[@intCast(dates.weekday(&value))] };
        },
        .month_name => {
            const value = dates.parse(first) orelse return;
            if (value.month == 0) return;
            out.value = .{ .text = dates.month_names[@intCast(value.month - 1)] };
        },
        .substring_index => {
            const count = integer(args[2]);
            out.value = .{ .text = "" };
            if (count == 0 or second.len == 0) return;
            writer.text(first);
            if (writer.full) return error.ProgramLimitExceeded;
            const text = writer.slice();
            out.value = .{ .text = text };
            if (count > 0) {
                var at: usize = 0;
                var left = count;
                while (std.mem.indexOf(u8, text[at..], second)) |found| {
                    left -= 1;
                    if (left == 0) {
                        out.value = .{ .text = text[0 .. at + found] };
                        return;
                    }
                    at += found + second.len;
                }
            } else {
                var end = text.len;
                var left = count;
                while (end >= second.len) {
                    if (!std.mem.eql(u8, text[end - second.len .. end], second)) {
                        end -= 1;
                        continue;
                    }
                    left += 1;
                    if (left == 0) {
                        out.value = .{ .text = text[end..] };
                        return;
                    }
                    end -= second.len;
                }
            }
        },
        .substring => {
            const total: i64 = @intCast(characters(first));
            var position = integer(args[1]);
            const length = if (args.len > 2) integer(args[2]) else total;
            out.value = .{ .text = "" };
            if (position == 0 or length <= 0) return;
            if (position < 0) position = total + position + 1;
            if (position < 1 or position > total) return;
            const start = offsetOf(first, @intCast(position - 1));
            const end = offsetOf(first, @intCast(@min((position - 1) +| length, total)));
            writer.text(first[start..end]);
            try finish(&writer, out);
        },
        .locate => {
            // (needle, haystack, position)
            const position = integer(args[2]);
            out.value = .{ .integer = 0 };
            if (position < 1 or position > @as(i64, @intCast(characters(second))) + 1) return;
            const start = offsetOf(second, @intCast(position - 1));
            const found = std.mem.indexOf(u8, second[start..], first) orelse return;
            out.value = .{ .integer = @intCast(characters(second[0 .. start + found]) + 1) };
        },
        .field => {
            out.value = .{ .integer = 0 };
            if (args[0] == .null_value) return;
            var numbers = true;
            for (args) |argument| numbers = numbers and argument != .text and argument != .bytes;
            for (args[1..], 1..) |argument, position| {
                if (argument == .null_value) continue;
                var buffer: [64]u8 = undefined;
                const same = if (numbers) numeric(argument) == numeric(args[0]) else std.ascii.eqlIgnoreCase(textOf(argument, &buffer), first);
                if (!same) continue;
                out.value = .{ .integer = @intCast(position) };
                return;
            }
        },
        .elt => {
            if (args[0] == .null_value) return;
            const position = integer(args[0]);
            if (position < 1 or position >= @as(i64, @intCast(args.len))) return;
            const chosen = args[@intCast(position)];
            if (chosen == .null_value) return;
            writer.text(textOf(chosen, &second_buffer));
            try finish(&writer, out);
        },
        .find_in_set => {
            out.value = .{ .integer = 0 };
            if (second.len == 0 or std.mem.indexOfScalar(u8, first, ',') != null) return;
            var parts = std.mem.splitScalar(u8, second, ',');
            var position: i64 = 1;
            while (parts.next()) |part| : (position += 1) {
                if (!std.ascii.eqlIgnoreCase(part, first)) continue;
                out.value = .{ .integer = position };
                return;
            }
        },
        .hex => switch (args[0]) {
            .integer, .float, .numeric => {
                const word: u64 = @bitCast(integer(args[0]));
                out.value = .{ .text = std.fmt.bufPrint(host.scratch, "{X}", .{word}) catch return error.TextCapacity };
            },
            else => out.value = .{ .text = try hexText(first, true, host.scratch) },
        },
        .unhex => {
            const odd = first.len % 2;
            if ((first.len + 1) / 2 > host.scratch.len) return error.ProgramLimitExceeded;
            var index: usize = 0;
            var value: u8 = 0;
            for (first, 0..) |byte, at| {
                const part = std.fmt.charToDigit(byte, 16) catch return;
                const low = (at + odd) % 2 == 1;
                value = if (low) value * 16 + part else part;
                if (low) {
                    host.scratch[index] = value;
                    index += 1;
                }
            }
            out.value = .{ .bytes = host.scratch[0..index] };
        },
        .sha1 => {
            var digest: [20]u8 = undefined;
            std.crypto.hash.Sha1.hash(first, &digest, .{});
            out.value = .{ .text = try hexText(&digest, false, host.scratch) };
        },
        .sha2 => {
            const sha2 = std.crypto.hash.sha2;
            var digest: [64]u8 = undefined;
            const size: usize = switch (integer(args[1])) {
                224 => 28,
                0, 256 => 32,
                384 => 48,
                512 => 64,
                else => return,
            };
            switch (size) {
                28 => sha2.Sha224.hash(first, digest[0..28], .{}),
                32 => sha2.Sha256.hash(first, digest[0..32], .{}),
                48 => sha2.Sha384.hash(first, digest[0..48], .{}),
                else => sha2.Sha512.hash(first, digest[0..64], .{}),
            }
            out.value = .{ .text = try hexText(digest[0..size], false, host.scratch) };
        },
        .crc32 => {
            var crc: u32 = 0xffffffff;
            for (first) |byte| {
                crc ^= byte;
                for (0..8) |_| crc = if ((crc & 1) != 0) (crc >> 1) ^ 0xedb88320 else crc >> 1;
            }
            out.value = .{ .integer = ~crc };
        },
        .ascii => out.value = .{ .integer = if (first.len == 0) 0 else first[0] },
        .char => {
            for (args) |argument| {
                if (argument == .null_value) continue;
                const code: u32 = @truncate(@as(u64, @bitCast(integer(argument))));
                var started = false;
                for ([_]u5{ 24, 16, 8, 0 }) |shift| {
                    const byte: u8 = @truncate(code >> shift);
                    if (byte == 0 and !started and shift != 0) continue;
                    started = true;
                    writer.byte(byte);
                }
            }
            if (!std.unicode.utf8ValidateSlice(writer.slice()) or std.mem.indexOfScalar(u8, writer.slice(), 0) != null) {
                out.message = "CHAR() made bytes that are not utf8mb4 text";
                return error.CharacterNotInRepertoire;
            }
            try finish(&writer, out);
        },
        .trim => {
            // (LEADING | TRAILING | BOTH, removed, text)
            var third_buffer: [64]u8 = undefined;
            var text = textOf(args[2], &third_buffer);
            if (second.len != 0 and first.len != 0) {
                if (first[0] != 'T') while (std.mem.startsWith(u8, text, second)) {
                    text = text[second.len..];
                };
                if (first[0] != 'L') while (std.mem.endsWith(u8, text, second)) {
                    text = text[0 .. text.len - second.len];
                };
            }
            writer.text(text);
            try finish(&writer, out);
        },
        .format => {
            // The number arrives rounded to its decimals as text.
            var text = first;
            if (text.len != 0 and text[0] == '-') {
                writer.byte('-');
                text = text[1..];
            }
            const dot = std.mem.indexOfScalar(u8, text, '.') orelse text.len;
            for (text[0..dot], 0..) |byte, index| {
                if (index != 0 and (dot - index) % 3 == 0) writer.byte(',');
                writer.byte(byte);
            }
            const decimals: usize = @intCast(@min(@max(integer(args[1]), 0), 30));
            if (decimals != 0) {
                writer.byte('.');
                const digits = if (dot < text.len) text[dot + 1 ..] else "";
                for (0..decimals) |index| writer.byte(if (index < digits.len) digits[index] else '0');
            }
            try finish(&writer, out);
        },
        .conv => {
            const from = @abs(integer(args[1]));
            const to_signed = integer(args[2]);
            const base = @abs(to_signed);
            if (from < 2 or from > 36 or base < 2 or base > 36) return;
            var text = std.mem.trim(u8, first, " ");
            const negative = text.len != 0 and text[0] == '-';
            if (negative) text = text[1..];
            var value: u64 = 0;
            for (text) |byte| {
                const part = std.fmt.charToDigit(byte, @intCast(from)) catch break;
                value = (value *| from) +| part;
            }
            if (negative) value = 0 -% value;
            const signed = to_signed < 0 and (value >> 63) != 0;
            if (signed) value = 0 -% value;
            var digits: [65]u8 = undefined;
            var at: usize = digits.len;
            while (at == digits.len or value != 0) {
                at -= 1;
                digits[at] = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ"[@intCast(value % base)];
                value /= base;
            }
            if (signed) writer.byte('-');
            writer.text(digits[at..]);
            try finish(&writer, out);
        },
        .ln => if (numeric(args[0]) > 0) floatResult(out, @log(numeric(args[0]))),
        .log2 => if (numeric(args[0]) > 0) floatResult(out, @log2(numeric(args[0]))),
        .log10 => if (numeric(args[0]) > 0) floatResult(out, @log10(numeric(args[0]))),
        .sqrt => if (numeric(args[0]) >= 0) floatResult(out, @sqrt(numeric(args[0]))),
        .strcmp => out.value = .{ .integer = switch (std.mem.order(u8, first, second)) {
            .lt => -1,
            .eq => 0,
            .gt => 1,
        } },
        .quote => {
            if (args[0] == .null_value) {
                out.value = .{ .text = "NULL" };
                return;
            }
            writer.byte('\'');
            for (first) |byte| {
                if (byte == '\'' or byte == '\\') writer.byte('\\');
                writer.byte(byte);
            }
            writer.byte('\'');
            try finish(&writer, out);
        },
        .insert => {
            var last_buffer: [64]u8 = undefined;
            const position = integer(args[1]);
            const length = integer(args[2]);
            const total: i64 = @intCast(characters(first));
            if (position < 1 or position > total) {
                writer.text(first);
                return finish(&writer, out);
            }
            const stop = if (length < 0) total else @min((position - 1) +| length, total);
            writer.text(first[0..offsetOf(first, @intCast(position - 1))]);
            writer.text(textOf(args[3], &last_buffer));
            writer.text(first[offsetOf(first, @intCast(stop))..]);
            try finish(&writer, out);
        },
        .bit_count => {
            const word: u64 = @bitCast(integer(args[0]));
            out.value = .{ .integer = @popCount(word) };
        },
        .inet_aton => {
            var parts = std.mem.splitScalar(u8, first, '.');
            var value: i64 = 0;
            var count: usize = 0;
            while (parts.next()) |part| : (count += 1) {
                if (count == 4) return;
                const byte = std.fmt.parseInt(u8, part, 10) catch return;
                value = value * 256 + byte;
            }
            if (count != 4) return;
            out.value = .{ .integer = value };
        },
        .inet_ntoa => {
            const number = integer(args[0]);
            if (number < 0 or number > 0xffffffff) return;
            const word: u32 = @intCast(number);
            out.value = .{ .text = std.fmt.bufPrint(host.scratch, "{d}.{d}.{d}.{d}", .{ word >> 24, (word >> 16) & 255, (word >> 8) & 255, word & 255 }) catch return error.TextCapacity };
        },
        .json_length => out.value = .{ .integer = jsonLength(first) },
        .json_depth => out.value = .{ .integer = jsonDepth(first) },
        .json_type => {
            const text = std.mem.trim(u8, first, " \t\r\n");
            if (text.len == 0) return;
            out.value = .{ .text = switch (text[0]) {
                '{' => "OBJECT",
                '[' => "ARRAY",
                '"' => "STRING",
                't', 'f' => "BOOLEAN",
                'n' => "NULL",
                else => if (std.mem.indexOfAny(u8, text, ".eE") != null) "DOUBLE" else "INTEGER",
            } };
        },
        .json_unquote => {
            const text = std.mem.trim(u8, first, " \t\r\n");
            if (text.len < 2 or text[0] != '"' or text[text.len - 1] != '"') {
                writer.text(first);
                return finish(&writer, out);
            }
            try unescapeJson(text[1 .. text.len - 1], &writer);
            try finish(&writer, out);
        },
        .json_path => {
            if (!jsonPath(first, &writer)) {
                out.message = "Invalid JSON path expression";
                return error.InvalidTextRepresentation;
            }
            try finish(&writer, out);
        },
        .enum_index => {
            // (label, the labels separated by a 0x01 byte ...)
            out.value = .{ .integer = 0 };
            var position: i64 = 1;
            for (args[1..]) |argument| {
                var buffer: [64]u8 = undefined;
                var parts = std.mem.splitScalar(u8, textOf(argument, &buffer), 1);
                while (parts.next()) |part| : (position += 1) {
                    if (!std.mem.eql(u8, part, first)) continue;
                    out.value = .{ .integer = position };
                    return;
                }
            }
        },
        .bin_text => {
            if (!std.unicode.utf8ValidateSlice(first) or std.mem.indexOfScalar(u8, first, 0) != null) {
                out.message = "Cannot convert binary bytes to character set utf8mb4";
                return error.CharacterNotInRepertoire;
            }
            writer.text(first);
            try finish(&writer, out);
        },
        .temporal_text => {
            // (a datetime's or time's text, its fractional digits)
            const wanted: usize = @intCast(@min(@max(integer(args[1]), 0), 6));
            if (std.mem.eql(u8, first, "-infinity")) {
                writer.text("0000-00-00 00:00:00");
                if (wanted != 0) writer.byte('.');
                for (0..wanted) |_| writer.byte('0');
                return finish(&writer, out);
            }
            const dot = std.mem.indexOfScalar(u8, first, '.') orelse first.len;
            writer.text(first[0..dot]);
            if (wanted != 0) {
                const given = first[@min(dot + 1, first.len)..];
                writer.byte('.');
                for (0..wanted) |index| writer.byte(if (index < given.len) given[index] else '0');
            }
            try finish(&writer, out);
        },
        .time_text => {
            const micros = dates.parseTime(first) orelse return;
            dates.writeTime(&writer, micros);
            try finish(&writer, out);
        },
        .clamp => {
            // (value, lowest, highest, the column's name)
            const given = wholeNumber(args[0]);
            const held = @min(@max(given, wholeNumber(args[1])), wholeNumber(args[2]));
            var name_buffer: [64]u8 = undefined;
            if (held != given) host.state.noteClamped(textOf(args[3], &name_buffer));
            const digits = std.fmt.bufPrint(host.scratch, "{d}", .{held}) catch return error.ProgramLimitExceeded;
            out.value = .{ .numeric = digits };
        },
        .set_variable => {
            try host.state.assign(first, args[1]);
            if (args[1] == .null_value) return;
            writer.text(second);
            try finish(&writer, out);
        },
        .set_insert_id => {
            if (args[0] == .null_value) {
                host.state.set_insert_id = 0;
                return;
            }
            const number = integer(args[0]);
            host.state.set_insert_id = @bitCast(number);
            out.value = .{ .integer = number };
        },
        .get_integer, .get_float, .get_decimal, .get_text => {
            const variable = host.state.find(first) orelse return;
            if (variable.kind == .null_value) return;
            switch (id) {
                .get_integer => out.value = .{ .integer = std.fmt.parseInt(i64, variable.slice(), 10) catch return },
                .get_float => out.value = .{ .float = std.fmt.parseFloat(f64, variable.slice()) catch return },
                .get_decimal => out.value = .{ .numeric = variable.slice() },
                else => out.value = .{ .text = variable.slice() },
            }
        },
        .column_type => {
            var third_buffer: [64]u8 = undefined;
            columnType(first, second, textOf(args[2], &third_buffer), &writer);
            try finish(&writer, out);
        },
        .foreign_part => {
            // (pg_get_constraintdef, what, position from 1); NULL when it
            // is no foreign key: 0 the column, 1 the referenced schema (''
            // when it is not written), 2 table, 3 column, 4 ON DELETE, 5 ON
            // UPDATE, 6 the number of columns, 7 '1' while the table does
            // not exist
            var key: model.Key = .{};
            if (!foreignKey(first, &key)) return;
            const place = integer(args[2]);
            const at: usize = if (place > 0 and place <= key.count) @intCast(place - 1) else 0;
            const none: []const u8 = "NO ACTION";
            const text = switch (integer(args[1])) {
                0 => key.elements[at],
                1 => key.other_schema,
                2 => key.other,
                3 => key.other_elements[at],
                4 => if (key.on_delete.len == 0) none else key.on_delete,
                5 => if (key.on_update.len == 0) none else key.on_update,
                6 => {
                    writer.padded(key.count, 1);
                    return finish(&writer, out);
                },
                else => if (key.waiting) "1" else "0",
            };
            var index: usize = 0;
            while (index < text.len) : (index += 1) {
                writer.byte(text[index]);
                // (a quote in a quoted name is doubled)
                if (text[index] == '"') index += 1;
            }
            try finish(&writer, out);
        },
        .default_text => {
            // (stored expression, 0: its MySQL text, 1: '1' for an
            // expression); NULL for DEFAULT NULL
            if (nullDefault(first)) return;
            const expression = defaultText(first, &writer);
            if (integer(args[1]) != 0) {
                writer.len = 0;
                writer.byte(if (expression) '1' else '0');
            }
            try finish(&writer, out);
        },
        .key_part => {
            // (an index element's text, 0: its column, 1: its prefix length)
            const part = keyPart(first) orelse return;
            if (integer(args[1]) == 0) {
                writer.text(part.name);
            } else {
                if (part.prefix == 0) return;
                writer.padded(part.prefix, 1);
            }
            try finish(&writer, out);
        },
        .distinct => {
            // (sorted strings separated by a 0x01 byte, separator)
            var parts = std.mem.splitScalar(u8, first, 1);
            var last: ?[]const u8 = null;
            while (parts.next()) |part| {
                if (last) |previous| {
                    if (std.ascii.eqlIgnoreCase(previous, part)) continue;
                    writer.text(second);
                }
                writer.text(part);
                last = part;
            }
            try finish(&writer, out);
        },
        .raise => {
            writer.text(first);
            out.message = writer.slice();
            return error.UnsupportedStatement;
        },
    }
}

const Part = enum { YEAR, QUARTER, MONTH, WEEK, DAY, HOUR, MINUTE, SECOND, MICROSECOND, DAYOFWEEK, WEEKDAY, DAYOFYEAR, YEARWEEK, TO_DAYS, TO_SECONDS, TIME_TO_SEC, YEAR_MONTH, DAY_HOUR, DAY_MINUTE, DAY_SECOND, HOUR_MINUTE, HOUR_SECOND, MINUTE_SECOND };

fn datePart(unit: []const u8, text: []const u8, mode: i64, out: *HostResult) Error!void {
    const part = std.meta.stringToEnum(Part, unit) orelse return error.UnsupportedStatement;
    switch (part) {
        .HOUR, .MINUTE, .SECOND, .MICROSECOND, .TIME_TO_SEC, .HOUR_MINUTE, .HOUR_SECOND, .MINUTE_SECOND => {
            const parsed: i64 = dates.parseTime(text) orelse blk: {
                // A date has the time 00:00:00.
                if (dates.parse(text) == null) return;
                break :blk 0;
            };
            const micros: i64 = if (parsed < 0) -parsed else parsed;
            const seconds = @divTrunc(micros, 1000000);
            const hour = @divTrunc(seconds, 3600);
            const minute = @mod(@divTrunc(seconds, 60), 60);
            const second = @mod(seconds, 60);
            const number: i64 = switch (part) {
                .HOUR => hour,
                .MINUTE => minute,
                .SECOND => second,
                .MICROSECOND => @mod(micros, 1000000),
                .TIME_TO_SEC => if (parsed < 0) -seconds else seconds,
                .HOUR_MINUTE => hour * 100 + minute,
                .HOUR_SECOND => hour * 10000 + minute * 100 + second,
                else => minute * 100 + second,
            };
            out.value = .{ .integer = number };
            return;
        },
        else => {},
    }
    const value = dates.parse(text) orelse return;
    switch (part) {
        .YEAR, .MONTH, .DAY, .QUARTER, .YEAR_MONTH => {},
        else => if (value.zero()) return,
    }
    var year: i64 = 0;
    const number: i64 = switch (part) {
        .YEAR => value.year,
        .QUARTER => @divTrunc(value.month + 2, 3),
        .MONTH => value.month,
        .WEEK => dates.week(&value, mode, &year),
        .DAY => value.day,
        .DAYOFWEEK => @mod(dates.weekday(&value) + 1, 7) + 1,
        .WEEKDAY => dates.weekday(&value),
        .DAYOFYEAR => dates.dayOfYear(&value),
        .YEARWEEK => blk: {
            const found = dates.week(&value, mode | 2, &year);
            break :blk year * 100 + found;
        },
        .TO_DAYS => dates.days(&value) + 719528,
        .TO_SECONDS => (dates.days(&value) + 719528) * 86400 + dates.daySeconds(&value),
        .YEAR_MONTH => value.year * 100 + value.month,
        .DAY_HOUR => value.day * 100 + value.hour,
        .DAY_MINUTE => value.day * 10000 + value.hour * 100 + value.minute,
        .DAY_SECOND => value.day * 1000000 + value.hour * 10000 + value.minute * 100 + value.second,
        else => return error.UnsupportedStatement,
    };
    out.value = .{ .integer = number };
}

const Composite = struct { name: []const u8, first: usize, last: usize };
const composites = [_]Composite{
    .{ .name = "YEAR_MONTH", .first = 0, .last = 1 },
    .{ .name = "DAY_HOUR", .first = 2, .last = 3 },
    .{ .name = "DAY_MINUTE", .first = 2, .last = 4 },
    .{ .name = "DAY_SECOND", .first = 2, .last = 5 },
    .{ .name = "DAY_MICROSECOND", .first = 2, .last = 6 },
    .{ .name = "HOUR_MINUTE", .first = 3, .last = 4 },
    .{ .name = "HOUR_SECOND", .first = 3, .last = 5 },
    .{ .name = "HOUR_MICROSECOND", .first = 3, .last = 6 },
    .{ .name = "MINUTE_SECOND", .first = 4, .last = 5 },
    .{ .name = "MINUTE_MICROSECOND", .first = 4, .last = 6 },
    .{ .name = "SECOND_MICROSECOND", .first = 5, .last = 6 },
};
const Single = struct { name: []const u8, unit: []const u8, scale: f64 };
const singles = [_]Single{
    .{ .name = "MICROSECOND", .unit = "microseconds", .scale = 1 },
    .{ .name = "SECOND", .unit = "seconds", .scale = 1 },
    .{ .name = "MINUTE", .unit = "minutes", .scale = 1 },
    .{ .name = "HOUR", .unit = "hours", .scale = 1 },
    .{ .name = "DAY", .unit = "days", .scale = 1 },
    .{ .name = "WEEK", .unit = "days", .scale = 7 },
    .{ .name = "MONTH", .unit = "months", .scale = 1 },
    .{ .name = "QUARTER", .unit = "months", .scale = 3 },
    .{ .name = "YEAR", .unit = "years", .scale = 1 },
};

/// An INTERVAL unit's name.
pub fn intervalUnit(name: []const u8) bool {
    for (&composites) |*entry| if (std.ascii.eqlIgnoreCase(entry.name, name)) return true;
    for (&singles) |*entry| if (std.ascii.eqlIgnoreCase(entry.name, name)) return true;
    return false;
}

/// INTERVAL 'text' UNIT as PostgreSQL interval text. Composite units split
/// the text at any punctuation, filling from the right.
pub fn intervalText(text_in: []const u8, unit: []const u8, out: *dates.Writer) Error!void {
    const text = std.mem.trim(u8, text_in, " ");
    const negative = text.len != 0 and text[0] == '-';
    const body = if (negative) text[1..] else text;
    const names = [_][]const u8{ "years", "months", "days", "hours", "minutes", "seconds", "microseconds" };
    for (&composites) |*composite| {
        if (!std.ascii.eqlIgnoreCase(composite.name, unit)) continue;
        var parts: [7]i64 = @splat(0);
        var count: usize = 0;
        var at: usize = 0;
        while (at < body.len) {
            if (!std.ascii.isDigit(body[at])) {
                at += 1;
                continue;
            }
            const start = at;
            while (at < body.len and std.ascii.isDigit(body[at])) at += 1;
            if (count == parts.len) return error.InvalidTextRepresentation;
            parts[count] = std.fmt.parseInt(i64, body[start..at], 10) catch return error.InvalidTextRepresentation;
            // A fraction's digits are left-aligned microseconds.
            if (composite.last == 6 and count == composite.last - composite.first) {
                var width = at - start;
                while (width < 6) : (width += 1) parts[count] *= 10;
            }
            count += 1;
        }
        if (count > composite.last - composite.first + 1) return error.InvalidTextRepresentation;
        for (0..count) |index| {
            if (index != 0) out.byte(' ');
            if (negative) out.byte('-');
            out.padded(parts[index], 1);
            out.byte(' ');
            out.text(names[composite.last + 1 - count + index]);
        }
        if (count == 0) out.text("0 days");
        return;
    }
    var whole = false;
    const number = numberPrefix(text, &whole);
    for (&singles) |*single| {
        if (!std.ascii.eqlIgnoreCase(single.name, unit)) continue;
        var buffer: [64]u8 = undefined;
        // Only SECOND keeps a fraction.
        const seconds = std.mem.eql(u8, single.name, "SECOND");
        const amount = (if (seconds) number else @round(number)) * single.scale;
        if (@abs(amount) > 1e12) return error.IntegerOverflow;
        out.text(std.fmt.bufPrint(&buffer, "{d} ", .{amount}) catch return error.TextCapacity);
        out.text(single.unit);
        return;
    }
    return error.UnsupportedStatement;
}

/// Elements of a top-level array, members of an object, else 1.
fn jsonLength(text_in: []const u8) i64 {
    const text = std.mem.trim(u8, text_in, " \t\r\n");
    if (text.len == 0 or (text[0] != '{' and text[0] != '[')) return 1;
    var depth: usize = 0;
    var commas: i64 = 0;
    var any = false;
    var quoted = false;
    var at: usize = 0;
    while (at < text.len) : (at += 1) {
        const byte = text[at];
        if (quoted) {
            if (byte == '\\') {
                at += 1;
            } else if (byte == '"') quoted = false;
            continue;
        }
        switch (byte) {
            '"' => {
                quoted = true;
                any = true;
            },
            '{', '[' => {
                any = any or depth != 0;
                depth += 1;
            },
            '}', ']' => depth -|= 1,
            ',' => commas += @intFromBool(depth == 1),
            ' ', '\t', '\r', '\n' => {},
            else => any = true,
        }
    }
    return if (any) commas + 1 else 0;
}

fn jsonDepth(text: []const u8) i64 {
    var depth: i64 = 0;
    var deepest: i64 = 1;
    var quoted = false;
    var at: usize = 0;
    while (at < text.len) : (at += 1) {
        const byte = text[at];
        if (quoted) {
            if (byte == '\\') {
                at += 1;
            } else if (byte == '"') quoted = false;
            continue;
        }
        switch (byte) {
            '{', '[' => {
                depth += 1;
                deepest = @max(deepest, depth);
            },
            '}', ']' => depth -= 1,
            ' ', '\t', '\r', '\n', ',', ':' => {},
            else => {
                quoted = byte == '"';
                deepest = @max(deepest, depth + 1);
            },
        }
    }
    return deepest;
}

fn unescapeJson(text: []const u8, out: *dates.Writer) Error!void {
    var at: usize = 0;
    while (at < text.len) : (at += 1) {
        if (text[at] != '\\' or at + 1 == text.len) {
            out.byte(text[at]);
            continue;
        }
        at += 1;
        switch (text[at]) {
            'n' => out.byte('\n'),
            't' => out.byte('\t'),
            'r' => out.byte('\r'),
            'b' => out.byte(8),
            'f' => out.byte(12),
            'u' => {
                if (at + 5 > text.len) return error.InvalidTextRepresentation;
                var code: u21 = std.fmt.parseInt(u16, text[at + 1 .. at + 5], 16) catch return error.InvalidTextRepresentation;
                at += 4;
                if (code >= 0xd800 and code < 0xdc00) {
                    if (at + 7 > text.len or text[at + 1] != '\\' or text[at + 2] != 'u') return error.InvalidTextRepresentation;
                    const low = std.fmt.parseInt(u16, text[at + 3 .. at + 7], 16) catch return error.InvalidTextRepresentation;
                    if (low < 0xdc00 or low > 0xdfff) return error.InvalidTextRepresentation;
                    code = 0x10000 + ((code - 0xd800) << 10) + (low - 0xdc00);
                    at += 6;
                }
                var bytes: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(code, &bytes) catch return error.InvalidTextRepresentation;
                out.text(bytes[0..len]);
            },
            else => out.byte(text[at]),
        }
    }
}

/// A MySQL JSON path as a strict PostgreSQL jsonpath: member names are
/// quoted, `**` becomes `.**`, `[last-1]` and `[1 to 3]` pass. False when
/// it is not a path.
pub fn jsonPath(text_in: []const u8, out: *dates.Writer) bool {
    const text = std.mem.trim(u8, text_in, " ");
    if (text.len == 0 or text[0] != '$') return false;
    out.text("strict $");
    var at: usize = 1;
    while (at < text.len) {
        switch (text[at]) {
            ' ' => at += 1,
            '*' => {
                if (at + 1 >= text.len or text[at + 1] != '*') return false;
                out.text(".**");
                at += 2;
            },
            '.' => {
                at += 1;
                while (at < text.len and text[at] == ' ') at += 1;
                if (at == text.len) return false;
                if (text[at] == '*') {
                    out.text(".*");
                    at += 1;
                } else if (text[at] == '"') {
                    const start = at;
                    at += 1;
                    while (at < text.len and text[at] != '"') at += if (text[at] == '\\') @as(usize, 2) else 1;
                    if (at >= text.len) return false;
                    at += 1;
                    out.byte('.');
                    out.text(text[start..at]);
                } else {
                    const start = at;
                    while (at < text.len and (std.ascii.isAlphanumeric(text[at]) or text[at] == '_' or text[at] == '$' or text[at] >= 0x80)) at += 1;
                    if (at == start) return false;
                    out.text(".\"");
                    out.text(text[start..at]);
                    out.byte('"');
                }
            },
            '[' => {
                const end = std.mem.indexOfScalar(u8, text[at..], ']') orelse return false;
                for (text[at + 1 .. at + end]) |byte| {
                    if (!std.ascii.isDigit(byte) and std.mem.indexOfScalar(u8, "*last-o t", byte) == null) return false;
                }
                out.text(text[at .. at + end + 1]);
                at += end + 1;
            },
            else => return false,
        }
    }
    return true;
}

/// Whether a path may match more than one value (its result is an array).
pub fn jsonPathWild(text: []const u8) bool {
    var quoted = false;
    for (text) |byte| {
        if (byte == '"') quoted = !quoted;
        if (!quoted and byte == '*') return true;
    }
    return std.mem.indexOf(u8, text, " to ") != null;
}

/// information_schema's COLUMN_TYPE from the domain a column has (empty:
/// none), its PostgreSQL type (format_type) and the domain's CHECK (an ENUM
/// or SET too long for a domain name).
pub fn columnType(domain: []const u8, base: []const u8, check: []const u8, out: *dates.Writer) void {
    if (domain.len != 0) {
        const mark = std.mem.indexOfScalar(u8, domain, '#') orelse domain.len;
        out.text(domain[0..mark]);
        if (!std.mem.startsWith(u8, domain, "enum#") and !std.mem.startsWith(u8, domain, "set#")) return;
        out.byte('(');
        var labels: Labels = .{ .text = check };
        var count: usize = 0;
        while (labels.next()) |label| : (count += 1) {
            if (count != 0) out.byte(',');
            out.byte('\'');
            out.text(label);
            out.byte('\'');
        }
        out.byte(')');
        return;
    }
    const names = [_][2][]const u8{
        .{ "smallint", "smallint" },
        .{ "integer", "int" },
        .{ "bigint", "bigint" },
        .{ "double precision", "double" },
        .{ "real", "float" },
        .{ "boolean", "tinyint(1)" },
        .{ "jsonb", "json" },
        .{ "bytea", "blob" },
        .{ "timestamp without time zone", "datetime" },
        .{ "timestamp with time zone", "timestamp" },
        .{ "time without time zone", "time" },
        .{ "character varying", "varchar(16383)" },
        .{ "numeric", "decimal(65,30)" },
        .{ "uuid", "char(36)" },
    };
    for (&names) |*pair| if (std.mem.eql(u8, base, pair[0])) return out.text(pair[1]);
    // With a modifier: numeric(10,2), character varying(20), timestamp(6) ...
    const prefixes = [_][2][]const u8{
        .{ "numeric(", "decimal" },
        .{ "character varying(", "varchar" },
        .{ "character(", "char" },
        .{ "timestamp(", "datetime" },
        .{ "time(", "time" },
    };
    for (&prefixes) |*pair| {
        if (!std.mem.startsWith(u8, base, pair[0])) continue;
        const open = pair[0].len - 1;
        const close = std.mem.indexOfScalar(u8, base, ')') orelse return out.text(pair[1]);
        const zoned = std.mem.eql(u8, pair[1], "datetime") and std.mem.endsWith(u8, base, "with time zone");
        out.text(if (zoned) "timestamp" else pair[1]);
        const modifier = base[open .. close + 1];
        if (!std.mem.eql(u8, modifier, "(0)")) out.text(modifier);
        return;
    }
    out.text(base);
}

/// Drops the casts and parentheses around a stored expression.
fn bare(text_in: []const u8) []const u8 {
    var text = std.mem.trim(u8, text_in, " ");
    while (true) {
        const before = text.len;
        // A trailing ::type (its name may have words and a modifier).
        if (std.mem.lastIndexOf(u8, text, "::")) |mark| {
            const tail = text[mark + 2 ..];
            for (tail) |byte| {
                if (!std.ascii.isAlphanumeric(byte) and std.mem.indexOfScalar(u8, " _.\"(),#", byte) == null) break;
            } else {
                var depth: i32 = 0;
                var quotes: usize = 0;
                for (text[0..mark]) |byte| {
                    if (byte == '\'') quotes += 1;
                    if (quotes % 2 != 0) continue;
                    if (byte == '(') depth += 1;
                    if (byte == ')') depth -= 1;
                }
                if (depth == 0 and quotes % 2 == 0) text = std.mem.trimEnd(u8, text[0..mark], " ");
            }
        }
        if (text.len >= 2 and text[0] == '(' and text[text.len - 1] == ')') {
            var depth: i32 = 0;
            const whole = for (text, 0..) |byte, index| {
                if (byte == '(') depth += 1;
                if (byte == ')') depth -= 1;
                if (depth == 0) break index == text.len - 1;
            } else false;
            if (whole) text = std.mem.trim(u8, text[1 .. text.len - 1], " ");
        }
        if (text.len == before) return text;
    }
}

/// A column default as MySQL shows it, from the engine's expression; true
/// for an expression (DEFAULT_GENERATED), false for a plain value.
pub fn defaultText(stored: []const u8, out: *dates.Writer) bool {
    const text = bare(stored);
    if (text.len >= 2 and text[0] == '\'' and text[text.len - 1] == '\'') {
        const value = text[1 .. text.len - 1];
        if (std.mem.eql(u8, value, "-infinity")) {
            out.text(if (std.mem.indexOf(u8, stored, "timestamp") != null) "0000-00-00 00:00:00" else "0000-00-00");
            return false;
        }
        var at: usize = 0;
        while (at < value.len) : (at += 1) {
            out.byte(value[at]);
            if (value[at] == '\'') at += 1;
        }
        return false;
    }
    if (prefixEnd(text) == text.len and text.len != 0) {
        out.text(text);
        return false;
    }
    if (std.mem.indexOf(u8, text, "statement_timestamp()") != null and std.mem.indexOf(u8, text, "interval") == null) {
        const date = std.mem.endsWith(u8, std.mem.trimEnd(u8, stored, ") "), "::date");
        out.text(if (date) "curdate()" else "CURRENT_TIMESTAMP");
        if (std.mem.indexOf(u8, text, "millisecond") != null) out.text("(3)");
        if (std.mem.startsWith(u8, text, "statement_timestamp()")) out.text(if (date) "" else "(6)");
        return true;
    }
    out.text(text);
    return true;
}

/// `DEFAULT NULL`, which MySQL tells from no default nowhere.
pub fn nullDefault(stored: []const u8) bool {
    return std.ascii.eqlIgnoreCase(bare(stored), "NULL");
}

/// A foreign key to a table that does not exist, declared while
/// foreign_key_checks is 0, is a CHECK constraint that is NOT ENFORCED:
///
///     CHECK ('waiting foreign key: REFERENCES "public"."p" ("id") ON DELETE
///            CASCADE' <> '' AND ROW ("p_id") IS NOT NULL) NOT ENFORCED
///
/// So it is part of its table's definition: in the catalog, the log and
/// every checkpoint, changed by the transaction that changes it, renamed
/// with its columns and dropped with its table. It becomes the foreign key
/// it says when the table comes.
pub const waiting_mark = "'waiting foreign key: ";

/// Reads a foreign key's definition as the engine prints it, or a waiting
/// one's CHECK. The key's slices are parts of `text`; its name is not set.
pub fn foreignKey(text: []const u8, out: *model.Key) bool {
    out.* = .{ .kind = .foreign };
    var reader: KeyReader = .{ .text = text };
    if (std.mem.indexOf(u8, text, waiting_mark)) |mark| {
        out.waiting = true;
        reader.at = mark + waiting_mark.len;
        if (!reader.reference(out)) return false;
        reader.at = (std.mem.indexOfPos(u8, text, reader.at, "ROW") orelse return false) + 3;
        const count = reader.names(&out.elements) orelse return false;
        return count == out.count;
    }
    if (!reader.word("FOREIGN KEY")) return false;
    const count = reader.names(&out.elements) orelse return false;
    return reader.reference(out) and count == out.count;
}

const KeyReader = struct {
    text: []const u8,
    at: usize = 0,

    fn word(self: *KeyReader, wanted: []const u8) bool {
        while (self.at < self.text.len and self.text[self.at] == ' ') self.at += 1;
        if (!std.mem.startsWith(u8, self.text[self.at..], wanted)) return false;
        self.at += wanted.len;
        return true;
    }

    fn name(self: *KeyReader) ?[]const u8 {
        if (self.word("\"")) {
            const start = self.at;
            while (self.at < self.text.len) : (self.at += 1) {
                if (self.text[self.at] != '"') continue;
                if (self.at + 1 < self.text.len and self.text[self.at + 1] == '"') {
                    self.at += 1;
                    continue;
                }
                self.at += 1;
                return self.text[start .. self.at - 1];
            }
            return null;
        }
        const start = self.at;
        while (self.at < self.text.len and std.mem.indexOfScalar(u8, " .,()'\"", self.text[self.at]) == null) self.at += 1;
        return if (self.at == start) null else self.text[start..self.at];
    }

    /// `(a, b)`; the number of names.
    fn names(self: *KeyReader, out: *[32][]const u8) ?u8 {
        if (!self.word("(")) return null;
        var count: u8 = 0;
        while (count < out.len) {
            out[count] = self.name() orelse return null;
            count += 1;
            if (self.word(",")) continue;
            return if (self.word(")")) count else null;
        }
        return null;
    }

    /// `REFERENCES schema.table (columns) ON ...`.
    fn reference(self: *KeyReader, out: *model.Key) bool {
        if (!self.word("REFERENCES")) return false;
        out.other = self.name() orelse return false;
        if (self.word(".")) {
            out.other_schema = out.other;
            out.other = self.name() orelse return false;
        }
        out.count = self.names(&out.other_elements) orelse return false;
        _ = self.word("MATCH FULL");
        while (true) {
            const target = if (self.word("ON DELETE")) &out.on_delete else if (self.word("ON UPDATE")) &out.on_update else return true;
            target.* = for ([_][]const u8{ "CASCADE", "RESTRICT", "SET NULL", "SET DEFAULT" }) |action| {
                if (self.word(action)) break action;
            } else if (self.word("NO ACTION")) "" else return false;
        }
    }
};

pub const KeyPart = struct { name: []const u8, prefix: i64 = 0 };

/// The column behind an index element the MySQL layer made: `c`,
/// `lower(c)`, `substring(c, 1, n)`; null for any other expression.
pub fn keyPart(element: []const u8) ?KeyPart {
    var text = bare(element);
    var out: KeyPart = .{ .name = "" };
    if (std.mem.startsWith(u8, text, "lower(") and text[text.len - 1] == ')') text = bare(text[6 .. text.len - 1]);
    for ([_][]const u8{ "\"substring\"(", "substring(", "substr(" }) |name| {
        if (!std.mem.startsWith(u8, text, name) or text[text.len - 1] != ')') continue;
        const inner = text[name.len .. text.len - 1];
        const comma = std.mem.lastIndexOfScalar(u8, inner, ',') orelse return null;
        const first = std.mem.lastIndexOfScalar(u8, inner[0..comma], ',') orelse return null;
        out.prefix = std.fmt.parseInt(i64, std.mem.trim(u8, inner[comma + 1 ..], " "), 10) catch return null;
        text = bare(inner[0..first]);
        break;
    }
    if (text.len >= 2 and text[0] == '"' and text[text.len - 1] == '"') text = text[1 .. text.len - 1] else {
        for (text) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '$' and byte < 0x80) return null;
    }
    if (text.len == 0) return null;
    out.name = text;
    return out;
}

/// The string literals of an ENUM's or SET's CHECK expression, in order
/// (doubled quotes kept, as COLUMN_TYPE prints them).
pub const Labels = struct {
    text: []const u8,
    at: usize = 0,

    pub fn next(self: *Labels) ?[]const u8 {
        while (self.at < self.text.len and self.text[self.at] != '\'') self.at += 1;
        if (self.at >= self.text.len) return null;
        self.at += 1;
        const start = self.at;
        while (self.at < self.text.len) : (self.at += 1) {
            if (self.text[self.at] != '\'') continue;
            if (self.at + 1 < self.text.len and self.text[self.at + 1] == '\'') {
                self.at += 1;
                continue;
            }
            const label = self.text[start..self.at];
            self.at += 1;
            return label;
        }
        return null;
    }
};
