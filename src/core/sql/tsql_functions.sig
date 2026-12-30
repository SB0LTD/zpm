//! SQL Server's functions where its rules for a value differ from every
//! built-in of the engine (Layer 0, tsql lane): dates by part, CONVERT's
//! styles, LIKE with [sets], CHARINDEX and its kin over strings compared as
//! the default collation does, FORMAT, HASHBYTES, TRY_CONVERT.
//!
//! Pure functions of their arguments. The binder resolves the `tsql_*`
//! names here only after every built-in and user function failed to match,
//! so no PostgreSQL statement pays for them (binder.sig, tsqlForm); a call
//! evaluates through `call` (expr.sig, hostCall) with a value.HostValue for
//! each argument. A result is built in the caller's scratch.
const std = @import("std");
const types = @import("types.sig");
const value = @import("value.sig");
const temporal = @import("temporal.sig");
const unicode_case = @import("unicode_case.sig");
const digests = @import("ext_pgcrypto.sig");
const tsql_types = @import("tsql_types.sig");
const Error = types.Error;
const HostValue = value.HostValue;
const Class = tsql_types.Class;

/// The longest string one of these builds; a longer one is 54000.
pub const scratch_bytes = 16384;

/// Ids from here on are this file's, below it an embedding program's.
pub const first_id: u16 = 0x8000;

const Id = enum(u8) {
    dateshift, dateback, adddate, truncdate, datediff, datediffbig, datepart, datename, eomonth, dateparts, withoffset, parsedate, @"try", text, tobytes, datalength,
    unhex, narrow, hash, like, replace, charindex, patindex, stuff, quotename, strnumber, format, escape, parsename, isdate, isnumeric, unescape, xmltext, tiny,
};

const Entry = struct { least: u8, most: u8, result: types.Type };

fn entryOf(id: Id) Entry {
    return switch (id) {
        .dateshift, .dateback => .{ .least = 2, .most = 2, .result = .timestamp },
        .adddate => .{ .least = 3, .most = 3, .result = .timestamp },
        .truncdate => .{ .least = 2, .most = 2, .result = .timestamp },
        .datediff => .{ .least = 3, .most = 3, .result = .int4 },
        .datediffbig => .{ .least = 3, .most = 3, .result = .int8 },
        .datepart => .{ .least = 2, .most = 2, .result = .int4 },
        .datename => .{ .least = 2, .most = 2, .result = .text },
        .eomonth => .{ .least = 2, .most = 2, .result = .date },
        .dateparts => .{ .least = 7, .most = 7, .result = .timestamp },
        .withoffset => .{ .least = 2, .most = 2, .result = .timestamptz },
        .parsedate => .{ .least = 2, .most = 2, .result = .text },
        .@"try" => .{ .least = 5, .most = 5, .result = .text },
        .text => .{ .least = 2, .most = 3, .result = .text },
        .tobytes => .{ .least = 2, .most = 2, .result = .bytea },
        .datalength => .{ .least = 2, .most = 2, .result = .int4 },
        .unhex => .{ .least = 2, .most = 2, .result = .bytea },
        .narrow => .{ .least = 1, .most = 1, .result = .bytea },
        .hash => .{ .least = 2, .most = 2, .result = .bytea },
        .like => .{ .least = 4, .most = 4, .result = .boolean },
        .replace => .{ .least = 3, .most = 3, .result = .text },
        .charindex => .{ .least = 2, .most = 3, .result = .int4 },
        .patindex => .{ .least = 2, .most = 2, .result = .int4 },
        .stuff => .{ .least = 4, .most = 4, .result = .text },
        .quotename => .{ .least = 1, .most = 2, .result = .text },
        .strnumber => .{ .least = 1, .most = 3, .result = .text },
        .format => .{ .least = 2, .most = 3, .result = .text },
        .escape => .{ .least = 2, .most = 2, .result = .text },
        .parsename => .{ .least = 2, .most = 2, .result = .text },
        .isdate, .isnumeric => .{ .least = 1, .most = 1, .result = .int4 },
        .unescape, .xmltext => .{ .least = 1, .most = 1, .result = .text },
        .tiny => .{ .least = 1, .most = 1, .result = .int4 },
    };
}

/// The function `name` (`tsql_...`) over `count` arguments, null: none.
pub fn resolve(name: []const u8, count: usize) ?value.HostFunction {
    if (!std.mem.startsWith(u8, name, "tsql_")) return null;
    const id = std.meta.stringToEnum(Id, name[5..]) orelse return null;
    const entry = entryOf(id);
    if (count < entry.least or count > entry.most) return null;
    return .{ .id = first_id | @as(u16, @intFromEnum(id)), .result = entry.result };
}

const Out = struct {
    bytes: []u8,
    len: usize = 0,

    fn put(self: *Out, bytes: []const u8) Error!void {
        if (bytes.len > self.bytes.len - self.len) return error.ProgramLimitExceeded;
        @memcpy(self.bytes[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
    }

    fn byte(self: *Out, one: u8) Error!void {
        return self.put(&.{one});
    }

    fn print(self: *Out, comptime form: []const u8, args: anytype) Error!void {
        const made = std.fmt.bufPrint(self.bytes[self.len..], form, args) catch return error.ProgramLimitExceeded;
        self.len += made.len;
    }

    fn slice(self: *const Out) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// Evaluates function `id`. Any NULL argument gives NULL.
pub fn call(id: u16, args: []const HostValue, out: *value.HostResult, scratch: []u8) Error!void {
    out.* = .{};
    for (args) |arg| if (arg == .null_value) return;
    var built: Out = .{ .bytes = scratch };
    const which: Id = @enumFromInt(@as(u8, @truncate(id)));
    out.value = evaluate(which, args, &built) catch |err| {
        out.message = switch (err) {
            error.InvalidDatetimeFormat => "Conversion failed when converting date and/or time from character string.",
            error.DatetimeFieldOverflow => "Adding a value to a date column caused an overflow.",
            error.UnsupportedStatement => "This datepart is not supported by date function dateadd for data type date.",
            error.IntegerOverflow => "The datediff function resulted in an overflow. The number of dateparts separating two date/time instances is too large. Try to use datediff with a less precise datepart.",
            error.SubstringError => "Invalid length parameter passed to the function.",
            error.InvalidEscapeSequence => "The invalid escape character was specified in a LIKE predicate.",
            error.CheckViolation => "value for domain \"tinyint\" is out of range",
            error.ProgramLimitExceeded => "The string this function builds is longer than it supports.",
            else => "",
        };
        return err;
    };
}

fn evaluate(which: Id, args: []const HostValue, out: *Out) Error!HostValue {
    var buffer: [64]u8 = undefined;
    switch (which) {
        .dateshift, .dateback => {
            const days = try number(args[1]);
            const moment = try momentOf(args[0], .mdy);
            const delta: i64 = @intFromFloat(@round(days * 86400000000.0));
            return stamp(out, .{ .us = moment.us + (if (which == .dateshift) delta else -delta) });
        },
        .adddate => {
            const moment = try momentOf(args[0], .mdy);
            const part = try partOf(args[1]);
            const amount = try integer(args[2]);
            if (amount > std.math.maxInt(i32) or amount < std.math.minInt(i32)) return error.NumericValueOutOfRange;
            // A `date` has no time to add to.
            if (args[0] == .text and args[0].text.len == 10 and args[0].text[4] == '-') switch (part) {
                .hour, .minute, .second, .millisecond, .microsecond, .nanosecond => return error.UnsupportedStatement,
                else => {},
            };
            return stampAs(out, args[0], try addPart(moment, part, amount));
        },
        .truncdate => {
            const moment = try momentOf(args[0], .mdy);
            return stampAs(out, args[0], try truncate(moment, try partOf(args[1])));
        },
        .datediff, .datediffbig => {
            const difference = try crossed(try partOf(args[0]), try momentOf(args[1], .mdy), try momentOf(args[2], .mdy));
            if (which == .datediff and (difference > 2147483647 or difference < -2147483648)) return error.IntegerOverflow;
            return .{ .integer = difference };
        },
        .datepart => return .{ .integer = partValue(try momentOf(args[1], .mdy), try partOf(args[0])) },
        .datename => {
            const part = try partOf(args[0]);
            const moment = try momentOf(args[1], .mdy);
            const shown = partValue(moment, part);
            switch (part) {
                .month => try out.put(month_names[@intCast(shown - 1)]),
                .weekday => try out.put(day_names[@intCast(shown - 1)]),
                .tzoffset => try writeOffset(out, moment.offset orelse 0),
                else => try out.print("{d}", .{shown}),
            }
            return .{ .text = out.slice() };
        },
        .eomonth => {
            const moment = try addPart(try momentOf(args[0], .mdy), .month, try integer(args[1]));
            const civil = moment.civil();
            try writeDate(out, .{ .year = civil.year, .month = civil.month, .day = temporal.monthLength(civil.year, civil.month) });
            return .{ .text = out.slice() };
        },
        .dateparts => {
            var parts: [7]i64 = undefined;
            for (args[0..7], &parts) |arg, *part| part.* = try integer(arg);
            if (parts[1] < 1 or parts[1] > 12 or parts[2] < 1 or parts[2] > temporal.monthLength(parts[0], parts[1]) or parts[3] < 0 or parts[3] > 23 or
                parts[4] < 0 or parts[4] > 59 or parts[5] < 0 or parts[5] > 59 or parts[6] < 0 or parts[6] > 999) return error.InvalidDatetimeFormat;
            return stamp(out, .{ .us = temporal.dateOf(parts[0], parts[1], parts[2]) * temporal.usecs_per_day + ((parts[3] * 60 + parts[4]) * 60 + parts[5]) * 1000000 + parts[6] * 1000 });
        },
        .withoffset => {
            var moment = try momentOf(args[0], .mdy);
            moment.offset = switch (args[1]) {
                .text => |text| offsetText(text) orelse return error.InvalidDatetimeFormat,
                else => @intCast(std.math.clamp(try integer(args[1]), -840, 840)),
            };
            return stamp(out, moment);
        },
        .parsedate => {
            const style = try integer(args[1]);
            const text = try textOf(args[0], &buffer);
            try writeMoment(out, try parseMoment(text, orderOf(style)));
            return .{ .text = out.slice() };
        },
        .@"try" => {
            const text = try textOf(args[0], &buffer);
            const kind = std.meta.stringToEnum(tsql_types.Kind, try textOf(args[1], &buffer)) orelse return .null_value;
            const accepted = attempt(out, text, kind, try integer(args[2]), try integer(args[3]), try integer(args[4])) catch return .null_value;
            return if (accepted) .{ .text = out.slice() } else .null_value;
        },
        .text => {
            const style: ?i64 = if (args.len == 3) try integer(args[2]) else null;
            try convertText(out, args[0], try classOf(args[1]), style);
            return .{ .text = out.slice() };
        },
        .tobytes => {
            const class = try classOf(args[1]);
            switch (class) {
                .bit, .tinyint => try out.byte(@truncate(@as(u64, @bitCast(try integer(args[0]))))),
                .smallint => try bigEndian(out, try integer(args[0]), 2),
                .int => try bigEndian(out, try integer(args[0]), 4),
                .bigint => try bigEndian(out, try integer(args[0]), 8),
                .single => try narrowed(out, try textOf(args[0], &buffer)),
                .uniqueidentifier => try guidBytes(out, try textOf(args[0], &buffer)),
                else => try utf16(out, try textOf(args[0], &buffer)),
            }
            return .{ .bytes = out.slice() };
        },
        // TINYINT, which the engine keeps as a smallint.
        .tiny => {
            const whole = try integer(args[0]);
            if (whole < 0 or whole > 255) return error.CheckViolation;
            return .{ .integer = whole };
        },
        .datalength => return .{ .integer = try size(args[0], try classOf(args[1])) },
        .unhex => {
            var text = try textOf(args[0], &buffer);
            const style = try integer(args[1]);
            if (style == 0) {
                try utf16(out, text);
                return .{ .bytes = out.slice() };
            }
            if (style == 1) {
                if (!std.ascii.startsWithIgnoreCase(text, "0x")) return error.InvalidTextRepresentation;
                text = text[2..];
            } else if (style != 2) return error.InvalidParameterValue;
            if (text.len % 2 != 0) return error.InvalidTextRepresentation;
            var at: usize = 0;
            while (at < text.len) : (at += 2) try out.byte(std.fmt.parseInt(u8, text[at..][0..2], 16) catch return error.InvalidTextRepresentation);
            return .{ .bytes = out.slice() };
        },
        .narrow => {
            try narrowed(out, try textOf(args[0], &buffer));
            return .{ .bytes = out.slice() };
        },
        .hash => {
            const name = try textOf(args[0], &buffer);
            const algorithms = [_]struct { []const u8, digests.Algorithm }{
                .{ "MD5", .md5 }, .{ "SHA", .sha1 }, .{ "SHA1", .sha1 }, .{ "SHA2_256", .sha256 }, .{ "SHA2_512", .sha512 },
            };
            for (algorithms) |entry| if (std.ascii.eqlIgnoreCase(entry[0], name)) {
                var digest: [64]u8 = undefined;
                const length = digests.digest(entry[1], if (args[1] == .bytes) args[1].bytes else try textOf(args[1], &buffer), &digest);
                try out.put(digest[0..length]);
                return .{ .bytes = out.slice() };
            };
            // An unknown algorithm is NULL in SQL Server too.
            return .null_value;
        },
        .like => {
            var first: [64]u8 = undefined;
            const text = try textOf(args[0], &first);
            const pattern = try textOf(args[1], &buffer);
            const escape = switch (args[2]) {
                .text => |written| written,
                else => return error.InvalidEscapeSequence,
            };
            return .{ .integer = @intFromBool(try matches(text, pattern, try escapeOf(escape), try integer(args[3]) != 0)) };
        },
        .replace => {
            var first: [64]u8 = undefined;
            var second: [64]u8 = undefined;
            const text = try textOf(args[0], &first);
            const wanted = try textOf(args[1], &second);
            const given = try textOf(args[2], &buffer);
            var at: usize = 0;
            while (at < text.len) {
                const length = if (wanted.len == 0) null else prefixLength(text[at..], wanted);
                if (length) |matched| {
                    try out.put(given);
                    at += matched;
                } else {
                    const step = sequence(text[at..]);
                    try out.put(text[at..][0..step]);
                    at += step;
                }
            }
            return .{ .text = out.slice() };
        },
        .charindex => {
            var first: [64]u8 = undefined;
            const wanted = try textOf(args[0], &first);
            const text = try textOf(args[1], &buffer);
            const from = if (args.len == 3) @max(1, try integer(args[2])) else 1;
            if (wanted.len == 0) return .{ .integer = 0 };
            var at: usize = 0;
            var index: i64 = 1;
            while (at < text.len) : (index += 1) {
                if (index >= from and prefixLength(text[at..], wanted) != null) return .{ .integer = index };
                at += sequence(text[at..]);
            }
            return .{ .integer = 0 };
        },
        .patindex => {
            var first: [64]u8 = undefined;
            var pattern = try textOf(args[0], &first);
            const text = try textOf(args[1], &buffer);
            const leading = pattern.len != 0 and pattern[0] == '%';
            if (leading) pattern = pattern[1..];
            var at: usize = 0;
            var index: i64 = 1;
            while (true) : (index += 1) {
                if (try matches(text[at..], pattern, null, false)) return .{ .integer = if (text.len == 0) 0 else index };
                if (!leading or at >= text.len) return .{ .integer = 0 };
                at += sequence(text[at..]);
            }
        },
        .stuff => {
            const text = try textOf(args[0], &buffer);
            const start = try integer(args[1]);
            const length = try integer(args[2]);
            var other: [64]u8 = undefined;
            const given = try textOf(args[3], &other);
            const total: i64 = @intCast(characters(text));
            if (start < 1 or length < 0 or start > total) return .null_value;
            const from = offsetOf(text, @intCast(start - 1));
            const to = offsetOf(text, @intCast(@min(start - 1 + length, total)));
            try out.put(text[0..from]);
            try out.put(given);
            try out.put(text[to..]);
            return .{ .text = out.slice() };
        },
        .quotename => {
            const text = try textOf(args[0], &buffer);
            if (characters(text) > 128) return .null_value;
            var other: [64]u8 = undefined;
            const quote = if (args.len == 2) try textOf(args[1], &other) else "[";
            if (quote.len == 0) return .null_value;
            const pair: [2]u8 = switch (quote[0]) {
                '[', ']' => "[]".*,
                '(', ')' => "()".*,
                '<', '>' => "<>".*,
                '{', '}' => "{}".*,
                '"', '\'', '`' => .{ quote[0], quote[0] },
                else => return .null_value,
            };
            try out.byte(pair[0]);
            for (text) |byte| {
                if (byte == pair[1]) try out.byte(byte);
                try out.byte(byte);
            }
            try out.byte(pair[1]);
            return .{ .text = out.slice() };
        },
        .strnumber => {
            const length = if (args.len > 1) try integer(args[1]) else 10;
            const decimals = if (args.len > 2) try integer(args[2]) else 0;
            if (length < 1 or length > 8000 or decimals < 0) return .null_value;
            var decimal = try Decimal.of(args[0], &buffer);
            decimal.round(@intCast(@min(decimals, 16)));
            var shown: [128]u8 = undefined;
            var text: Out = .{ .bytes = &shown };
            try decimal.write(&text, @intCast(@min(decimals, 16)), false);
            const width: usize = @intCast(length);
            var kept = text.slice();
            const whole = std.mem.indexOfScalar(u8, kept, '.') orelse kept.len;
            if (whole > width) {
                for (0..width) |_| try out.byte('*');
                return .{ .text = out.slice() };
            }
            if (kept.len > width) {
                decimal.round(if (width > whole + 1) width - whole - 1 else 0);
                text.len = 0;
                try decimal.write(&text, if (width > whole + 1) width - whole - 1 else 0, false);
                kept = text.slice();
            }
            for (kept.len..@max(width, kept.len)) |_| try out.byte(' ');
            try out.put(kept);
            return .{ .text = out.slice() };
        },
        .format => {
            var form_buffer: [64]u8 = undefined;
            const form = try textOf(args[1], &form_buffer);
            if (args.len == 3) {
                const culture = try textOf(args[2], &buffer);
                for ([_][]const u8{ "en-US", "en-us", "", "en" }) |known| {
                    if (std.mem.eql(u8, known, culture)) break;
                } else return error.UnsupportedStatement;
            }
            switch (args[0]) {
                .integer, .float, .numeric => try formatNumber(out, args[0], form),
                .text => |text| try formatMoment(out, try parseMoment(text, .mdy), form),
                else => return .null_value,
            }
            return .{ .text = out.slice() };
        },
        .escape => {
            var other: [64]u8 = undefined;
            if (!std.ascii.eqlIgnoreCase(try textOf(args[1], &other), "json")) return .null_value;
            for (try textOf(args[0], &buffer)) |byte| switch (byte) {
                '"' => try out.put("\\\""),
                '\\' => try out.put("\\\\"),
                '/' => try out.put("\\/"),
                8 => try out.put("\\b"),
                12 => try out.put("\\f"),
                '\n' => try out.put("\\n"),
                '\r' => try out.put("\\r"),
                '\t' => try out.put("\\t"),
                else => if (byte < 0x20) try out.print("\\u{x:0>4}", .{byte}) else try out.byte(byte),
            };
            return .{ .text = out.slice() };
        },
        .parsename => {
            const text = try textOf(args[0], &buffer);
            const wanted = try integer(args[1]);
            if (wanted < 1 or wanted > 4) return .null_value;
            var parts: [4][2]usize = undefined;
            var count: usize = 0;
            var at: usize = 0;
            while (true) {
                if (count == 4) return .null_value;
                var end = at;
                if (at < text.len and text[at] == '[') {
                    end = std.mem.indexOfScalarPos(u8, text, at, ']') orelse return .null_value;
                    parts[count] = .{ at + 1, end };
                    end += 1;
                } else {
                    while (end < text.len and text[end] != '.') end += 1;
                    parts[count] = .{ at, end };
                }
                count += 1;
                if (end >= text.len) break;
                if (text[end] != '.') return .null_value;
                at = end + 1;
            }
            const index: usize = @intCast(wanted);
            if (index > count) return .null_value;
            const part = parts[count - index];
            if (part[0] == part[1]) return .null_value;
            try out.put(text[part[0]..part[1]]);
            return .{ .text = out.slice() };
        },
        .isdate => {
            const text = try textOf(args[0], &buffer);
            if (std.mem.trim(u8, text, " ").len == 0) return .{ .integer = 0 };
            const moment = parseMoment(text, .mdy) catch return .{ .integer = 0 };
            return .{ .integer = @intFromBool(moment.civil().year >= 1753 and moment.offset == null) };
        },
        .isnumeric => {
            const text = std.mem.trim(u8, try textOf(args[0], &buffer), " ");
            if (text.len == 0) return .{ .integer = 0 };
            const plain = if (text[0] == '$') text[1..] else text;
            _ = std.fmt.parseFloat(f64, plain) catch return .{ .integer = 0 };
            for (plain) |byte| switch (byte) {
                '0'...'9', '.', '+', '-', 'e', 'E' => {},
                else => return .{ .integer = 0 },
            };
            return .{ .integer = 1 };
        },
        .xmltext => {
            for (try textOf(args[0], &buffer)) |byte| switch (byte) {
                '&' => try out.put("&amp;"),
                '<' => try out.put("&lt;"),
                '>' => try out.put("&gt;"),
                else => try out.byte(byte),
            };
            return .{ .text = out.slice() };
        },
        .unescape => {
            const text = try textOf(args[0], &buffer);
            var at: usize = 0;
            next: while (at < text.len) {
                for ([_][2][]const u8{ .{ "&amp;", "&" }, .{ "&lt;", "<" }, .{ "&gt;", ">" } }) |entity| if (std.mem.startsWith(u8, text[at..], entity[0])) {
                    try out.put(entity[1]);
                    at += entity[0].len;
                    continue :next;
                };
                try out.byte(text[at]);
                at += 1;
            }
            return .{ .text = out.slice() };
        },
    }
}

// ---- arguments -----------------------------------------------------------

fn textOf(arg: HostValue, buffer: *[64]u8) Error![]const u8 {
    return switch (arg) {
        .null_value => "",
        .text, .numeric => |text| text,
        .bytes => |bytes| bytes,
        .integer => |number_| std.fmt.bufPrint(buffer, "{d}", .{number_}) catch error.ProgramLimitExceeded,
        .float => |number_| {
            var out: Out = .{ .bytes = buffer };
            try writeFloat(&out, number_, 6);
            return out.slice();
        },
    };
}

fn integer(arg: HostValue) Error!i64 {
    return switch (arg) {
        .integer => |number_| number_,
        else => {
            const real = try number(arg);
            if (@abs(real) >= 9.2e18) return error.NumericValueOutOfRange;
            return @intFromFloat(@trunc(real));
        },
    };
}

fn number(arg: HostValue) Error!f64 {
    return switch (arg) {
        .integer => |number_| @floatFromInt(number_),
        .float => |number_| if (std.math.isFinite(number_)) number_ else error.NumericValueOutOfRange,
        .numeric, .text => |text| std.fmt.parseFloat(f64, std.mem.trim(u8, text, " ")) catch error.InvalidTextRepresentation,
        else => error.InvalidParameterValue,
    };
}

fn classOf(arg: HostValue) Error!Class {
    const code = try integer(arg);
    if (code < 0 or code >= @typeInfo(Class).@"enum".field_names.len) return error.InvalidParameterValue;
    return @enumFromInt(@as(u8, @intCast(code)));
}

// ---- strings as the default collation compares them ------------------------

fn sequence(text: []const u8) usize {
    const length = std.unicode.utf8ByteSequenceLength(text[0]) catch return 1;
    return @min(length, text.len);
}

fn codepoint(text: []const u8) u32 {
    return std.unicode.utf8Decode(text[0..sequence(text)]) catch text[0];
}

fn characters(text: []const u8) usize {
    var count: usize = 0;
    var at: usize = 0;
    while (at < text.len) : (count += 1) at += sequence(text[at..]);
    return count;
}

fn offsetOf(text: []const u8, index: usize) usize {
    var at: usize = 0;
    for (0..index) |_| {
        if (at >= text.len) break;
        at += sequence(text[at..]);
    }
    return at;
}

/// How many bytes of `text` match `wanted` in any letter case.
fn prefixLength(text: []const u8, wanted: []const u8) ?usize {
    var left: usize = 0;
    var right: usize = 0;
    while (right < wanted.len) {
        if (left >= text.len) return null;
        if (unicode_case.toLower(codepoint(text[left..])) != unicode_case.toLower(codepoint(wanted[right..]))) return null;
        left += sequence(text[left..]);
        right += sequence(wanted[right..]);
    }
    return left;
}

fn escapeOf(text: []const u8) Error!?u32 {
    if (text.len == 0) return null;
    if (sequence(text) != text.len) return error.InvalidEscapeSequence;
    return codepoint(text);
}

fn folded(cp: u32, exact: bool) u32 {
    return if (exact) cp else unicode_case.toLower(cp);
}

/// LIKE: `%`, `_`, `[a-z]`, `[^a-z]` and an escape character. The last `%`
/// is the only one retried, so the work is bounded by the lengths' product.
fn matches(text: []const u8, pattern: []const u8, escape: ?u32, exact: bool) Error!bool {
    var t: usize = 0;
    var p: usize = 0;
    var star: ?usize = null;
    var resume_at: usize = 0;
    while (true) {
        if (p < pattern.len and pattern[p] == '%' and escape != '%') {
            star = p + 1;
            resume_at = t;
            p += 1;
            continue;
        }
        if (t >= text.len) {
            if (p >= pattern.len) return true;
            return false;
        }
        const step = if (p < pattern.len) try single(codepoint(text[t..]), pattern[p..], escape, exact) else null;
        if (step) |used| {
            p += used;
            t += sequence(text[t..]);
            continue;
        }
        p = star orelse return false;
        resume_at += sequence(text[resume_at..]);
        t = resume_at;
    }
}

/// The pattern bytes that match one character, null when they do not.
fn single(cp: u32, pattern: []const u8, escape: ?u32, exact: bool) Error!?usize {
    const first = codepoint(pattern);
    const width = sequence(pattern);
    if (escape) |mark| if (first == mark) {
        if (width >= pattern.len) return null;
        const literal = codepoint(pattern[width..]);
        return if (folded(literal, exact) == folded(cp, exact)) width + sequence(pattern[width..]) else null;
    };
    if (first == '_') return width;
    if (first != '[') return if (folded(first, exact) == folded(cp, exact)) width else null;
    var at: usize = 1;
    const negated = at < pattern.len and pattern[at] == '^';
    if (negated) at += 1;
    const wanted = folded(cp, exact);
    var found = false;
    while (true) {
        // An unclosed set matches nothing.
        if (at >= pattern.len) return null;
        if (pattern[at] == ']') break;
        if (escape) |mark| if (codepoint(pattern[at..]) == mark and at + sequence(pattern[at..]) < pattern.len) {
            at += sequence(pattern[at..]);
        };
        const low = folded(codepoint(pattern[at..]), exact);
        at += sequence(pattern[at..]);
        if (at + 1 < pattern.len and pattern[at] == '-' and pattern[at + 1] != ']') {
            at += 1;
            const high = folded(codepoint(pattern[at..]), exact);
            at += sequence(pattern[at..]);
            if (wanted >= low and wanted <= high) found = true;
        } else if (low == wanted) found = true;
    }
    return if (found != negated) at + 1 else null;
}

// ---- bytes ---------------------------------------------------------------

fn bigEndian(out: *Out, number_: i64, count: usize) Error!void {
    const bits: u64 = @bitCast(number_);
    for (0..count) |index| try out.byte(@truncate(bits >> @intCast((count - 1 - index) * 8)));
}

fn utf16(out: *Out, text: []const u8) Error!void {
    var at: usize = 0;
    while (at < text.len) {
        const cp = codepoint(text[at..]);
        at += sequence(text[at..]);
        if (cp >= 0x10000) {
            const rest = cp - 0x10000;
            for ([_]u32{ 0xd800 | (rest >> 10), 0xdc00 | (rest & 0x3ff) }) |unit| try out.put(&.{ @truncate(unit), @truncate(unit >> 8) });
        } else try out.put(&.{ @truncate(cp), @truncate(cp >> 8) });
    }
}

/// varchar's bytes: Latin-1's characters as one byte, others as `?`, as a
/// conversion to a code page without them gives.
fn narrowed(out: *Out, text: []const u8) Error!void {
    var at: usize = 0;
    while (at < text.len) {
        const cp = codepoint(text[at..]);
        at += sequence(text[at..]);
        try out.byte(if (cp < 0x100) @truncate(cp) else '?');
    }
}

fn guidBytes(out: *Out, text: []const u8) Error!void {
    var raw: [16]u8 = undefined;
    var at: usize = 0;
    var used: usize = 0;
    while (at < text.len and used < 16) {
        if (text[at] == '-') {
            at += 1;
            continue;
        }
        if (at + 2 > text.len) return error.InvalidTextRepresentation;
        raw[used] = std.fmt.parseInt(u8, text[at..][0..2], 16) catch return error.InvalidTextRepresentation;
        used += 1;
        at += 2;
    }
    if (used != 16) return error.InvalidTextRepresentation;
    for ([_]usize{ 3, 2, 1, 0, 5, 4, 7, 6, 8, 9, 10, 11, 12, 13, 14, 15 }) |index| try out.byte(raw[index]);
}

fn size(arg: HostValue, class: Class) Error!i64 {
    var buffer: [64]u8 = undefined;
    return switch (class) {
        .bit, .tinyint => 1,
        .smallint => 2,
        .int, .real, .smalldatetime => 4,
        .bigint, .float, .money, .datetime, .datetime2 => 8,
        .date => 3,
        .time => 5,
        .datetimeoffset => 10,
        .uniqueidentifier => 16,
        .decimal => {
            var digits: u8 = 0;
            for (try textOf(arg, &buffer)) |byte| digits += @intFromBool(std.ascii.isDigit(byte));
            return tsql_types.decimalBytes(digits);
        },
        .binary => @intCast((try textOf(arg, &buffer)).len),
        .single => @intCast(characters(try textOf(arg, &buffer))),
        .national, .other => {
            const text = try textOf(arg, &buffer);
            var units: i64 = 0;
            var at: usize = 0;
            while (at < text.len) {
                units += if (codepoint(text[at..]) >= 0x10000) 2 else 1;
                at += sequence(text[at..]);
            }
            return units * 2;
        },
    };
}

// ---- dates ---------------------------------------------------------------

const Order = enum { mdy, dmy, ymd };

/// A local time, with the offset (minutes east) it was written with.
const Moment = struct {
    us: i64 = 0,
    offset: ?i32 = null,

    fn days(self: Moment) i64 {
        return @divFloor(self.us, temporal.usecs_per_day);
    }

    fn time(self: Moment) i64 {
        return @mod(self.us, temporal.usecs_per_day);
    }

    fn civil(self: Moment) temporal.Civil {
        return temporal.civilOf(self.days());
    }
};

const Part = enum { year, quarter, month, dayofyear, day, week, iso_week, weekday, hour, minute, second, millisecond, microsecond, nanosecond, tzoffset };

fn partOf(arg: HostValue) Error!Part {
    var buffer: [64]u8 = undefined;
    const text = try textOf(arg, &buffer);
    var lowered: [16]u8 = undefined;
    if (text.len > lowered.len) return error.InvalidParameterValue;
    for (text, 0..) |byte, index| lowered[index] = std.ascii.toLower(byte);
    return std.meta.stringToEnum(Part, lowered[0..text.len]) orelse error.InvalidParameterValue;
}

const month_names = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };
const day_names = [_][]const u8{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" };

/// Days since 2000-01-01 (a Saturday) to SQL Server's weekday, Sunday 1.
fn weekday(days: i64) i64 {
    return @mod(days + 6, 7) + 1;
}

fn dayOfYear(days: i64) i64 {
    return days - temporal.dateOf(temporal.civilOf(days).year, 1, 1) + 1;
}

fn isoWeek(days: i64) i64 {
    // The week of the Thursday of the same Monday-first week.
    const thursday = days - @mod(days + 5, 7) + 3;
    return @divFloor(dayOfYear(thursday) - 1, 7) + 1;
}

fn partValue(moment: Moment, part: Part) i64 {
    const civil = moment.civil();
    const time = moment.time();
    return switch (part) {
        .year => civil.year,
        .quarter => @divFloor(civil.month - 1, 3) + 1,
        .month => civil.month,
        .dayofyear => dayOfYear(moment.days()),
        .day => civil.day,
        .week => @divFloor(dayOfYear(moment.days()) - 1 + weekday(temporal.dateOf(civil.year, 1, 1)) - 1, 7) + 1,
        .iso_week => isoWeek(moment.days()),
        .weekday => weekday(moment.days()),
        .hour => @divFloor(time, temporal.usecs_per_hour),
        .minute => @mod(@divFloor(time, temporal.usecs_per_minute), 60),
        .second => @mod(@divFloor(time, temporal.usecs_per_second), 60),
        .millisecond => @divFloor(@mod(time, temporal.usecs_per_second), 1000),
        .microsecond => @mod(time, temporal.usecs_per_second),
        .nanosecond => @mod(time, temporal.usecs_per_second) * 1000,
        .tzoffset => moment.offset orelse 0,
    };
}

fn addPart(moment: Moment, part: Part, count: i64) Error!Moment {
    var out = moment;
    const months: i64 = switch (part) {
        .year => std.math.mul(i64, count, 12) catch return error.DatetimeFieldOverflow,
        .quarter => std.math.mul(i64, count, 3) catch return error.DatetimeFieldOverflow,
        .month => count,
        else => 0,
    };
    if (part == .year or part == .quarter or part == .month) {
        if (@abs(months) > 12 * 20000) return error.DatetimeFieldOverflow;
        const civil = moment.civil();
        const total = civil.year * 12 + civil.month - 1 + months;
        const year = @divFloor(total, 12);
        const month = @mod(total, 12) + 1;
        out.us = temporal.dateOf(year, month, @min(civil.day, temporal.monthLength(year, month))) * temporal.usecs_per_day + moment.time();
    } else {
        const unit: i64 = switch (part) {
            .dayofyear, .day, .weekday => temporal.usecs_per_day,
            .week, .iso_week => 7 * temporal.usecs_per_day,
            .hour => temporal.usecs_per_hour,
            .minute => temporal.usecs_per_minute,
            .second => temporal.usecs_per_second,
            .millisecond => 1000,
            .microsecond => 1,
            .nanosecond => 0,
            else => return error.InvalidParameterValue,
        };
        const delta = if (part == .nanosecond) @divTrunc(count, 1000) else std.math.mul(i64, count, unit) catch return error.DatetimeFieldOverflow;
        out.us = std.math.add(i64, moment.us, delta) catch return error.DatetimeFieldOverflow;
    }
    const year = out.civil().year;
    if (year < 1 or year > 9999) return error.DatetimeFieldOverflow;
    return out;
}

fn truncate(moment: Moment, part: Part) Error!Moment {
    const civil = moment.civil();
    const days: i64 = switch (part) {
        .year => temporal.dateOf(civil.year, 1, 1),
        .quarter => temporal.dateOf(civil.year, @divFloor(civil.month - 1, 3) * 3 + 1, 1),
        .month => temporal.dateOf(civil.year, civil.month, 1),
        .dayofyear, .day => moment.days(),
        .week => moment.days() - (weekday(moment.days()) - 1),
        .iso_week => moment.days() - @mod(moment.days() + 5, 7),
        .hour => return .{ .us = moment.us - @mod(moment.us, temporal.usecs_per_hour), .offset = moment.offset },
        .minute => return .{ .us = moment.us - @mod(moment.us, temporal.usecs_per_minute), .offset = moment.offset },
        .second => return .{ .us = moment.us - @mod(moment.us, temporal.usecs_per_second), .offset = moment.offset },
        .millisecond => return .{ .us = moment.us - @mod(moment.us, 1000), .offset = moment.offset },
        .microsecond => return moment,
        else => return error.InvalidParameterValue,
    };
    return .{ .us = days * temporal.usecs_per_day, .offset = moment.offset };
}

/// DATEDIFF: how many boundaries of the part lie between the two.
fn crossed(part: Part, from: Moment, to: Moment) Error!i64 {
    // datetimeoffset values differ in UTC.
    const a: i64 = from.us - @as(i64, from.offset orelse 0) * temporal.usecs_per_minute;
    const b: i64 = to.us - @as(i64, to.offset orelse 0) * temporal.usecs_per_minute;
    const left = temporal.civilOf(@divFloor(a, temporal.usecs_per_day));
    const right = temporal.civilOf(@divFloor(b, temporal.usecs_per_day));
    const unit: i64 = switch (part) {
        .year => return right.year - left.year,
        .quarter => return (right.year - left.year) * 4 + @divFloor(right.month - 1, 3) - @divFloor(left.month - 1, 3),
        .month => return (right.year - left.year) * 12 + right.month - left.month,
        .dayofyear, .day, .weekday => temporal.usecs_per_day,
        // Weeks begin on Sunday whatever DATEFIRST says.
        .week, .iso_week => return @divFloor(@divFloor(b, temporal.usecs_per_day) + 6, 7) - @divFloor(@divFloor(a, temporal.usecs_per_day) + 6, 7),
        .hour => temporal.usecs_per_hour,
        .minute => temporal.usecs_per_minute,
        .second => temporal.usecs_per_second,
        .millisecond => 1000,
        .microsecond => 1,
        .nanosecond => return std.math.mul(i64, b - a, 1000) catch error.IntegerOverflow,
        .tzoffset => return error.InvalidParameterValue,
    };
    return @divFloor(b, unit) - @divFloor(a, unit);
}

fn orderOf(style: i64) Order {
    return switch (style) {
        3, 4, 5, 6, 13, 103, 104, 105, 106, 113, 130, 131 => .dmy,
        2, 11, 12, 20, 21, 23, 25, 102, 111, 112, 120, 121, 126, 127 => .ymd,
        else => .mdy,
    };
}

fn momentOf(arg: HostValue, order: Order) Error!Moment {
    switch (arg) {
        .text => |text| return parseMoment(text, order),
        // A number is days since 1900-01-01.
        .integer, .float, .numeric => {
            const days = try number(arg);
            if (@abs(days) > 3000000) return error.DatetimeFieldOverflow;
            return .{ .us = temporal.dateOf(1900, 1, 1) * temporal.usecs_per_day + @as(i64, @intFromFloat(@round(days * 86400000000.0))) };
        },
        else => return error.InvalidDatetimeFormat,
    }
}

const Reader = struct {
    text: []const u8,
    at: usize = 0,

    fn peek(self: *const Reader) u8 {
        return if (self.at < self.text.len) self.text[self.at] else 0;
    }

    fn blanks(self: *Reader) void {
        while (self.peek() == ' ' or self.peek() == ',') self.at += 1;
    }

    fn digits(self: *Reader, count: *usize) i64 {
        var total: i64 = 0;
        count.* = 0;
        while (std.ascii.isDigit(self.peek()) and count.* < 9) : (self.at += 1) {
            total = total * 10 + (self.peek() - '0');
            count.* += 1;
        }
        return total;
    }

    fn month(self: *Reader) ?i64 {
        for (month_names, 1..) |name, index| {
            const rest = self.text[self.at..];
            const length = if (std.ascii.startsWithIgnoreCase(rest, name)) name.len else if (std.ascii.startsWithIgnoreCase(rest, name[0..3])) @as(usize, 3) else continue;
            self.at += length;
            return @intCast(index);
        }
        return null;
    }
};

fn offsetText(text: []const u8) ?i32 {
    if (std.ascii.eqlIgnoreCase(text, "Z")) return 0;
    if (text.len < 3 or (text[0] != '+' and text[0] != '-')) return null;
    const hours = std.fmt.parseInt(i32, text[1..3], 10) catch return null;
    var minutes: i32 = 0;
    if (text.len > 3) {
        const rest = if (text[3] == ':') text[4..] else text[3..];
        if (rest.len != 2) return null;
        minutes = std.fmt.parseInt(i32, rest, 10) catch return null;
    }
    if (hours > 15 or minutes > 59) return null;
    const total = hours * 60 + minutes;
    return if (text[0] == '-') -total else total;
}

fn fullYear(year: i64, count: usize) i64 {
    if (count > 2) return year;
    return if (year < 50) year + 2000 else year + 1900;
}

/// The date and time formats SQL Server reads, in the order of day, month
/// and year the style (or us_english) says for `1/2/2020`.
fn parseMoment(source: []const u8, order: Order) Error!Moment {
    var r: Reader = .{ .text = std.mem.trim(u8, source, " \t\r\n") };
    var year: i64 = 1900;
    var month: i64 = 1;
    var day: i64 = 1;
    var time: i64 = 0;
    var offset: ?i32 = null;
    var count: usize = 0;
    if (r.text.len == 0) return .{ .us = temporal.dateOf(1900, 1, 1) * temporal.usecs_per_day };
    const colon = std.mem.indexOfScalar(u8, r.text, ':');
    const only_time = if (colon) |at| at <= 2 else false;
    if (!only_time) {
        if (r.month()) |named| {
            // Jan 2 2020, January 2, 2020
            month = named;
            r.blanks();
            day = r.digits(&count);
            if (count == 0) return error.InvalidDatetimeFormat;
            if (count == 4) {
                year = day;
                day = 1;
            } else {
                r.blanks();
                const written = r.digits(&count);
                if (count == 0) return error.InvalidDatetimeFormat;
                year = fullYear(written, count);
            }
        } else {
            const first = r.digits(&count);
            if (count == 8) {
                year = @divFloor(first, 10000);
                month = @mod(@divFloor(first, 100), 100);
                day = @mod(first, 100);
            } else if (count == 6) {
                year = fullYear(@divFloor(first, 10000), 2);
                month = @mod(@divFloor(first, 100), 100);
                day = @mod(first, 100);
            } else if (count == 0) {
                return error.InvalidDatetimeFormat;
            } else {
                const first_count = count;
                const separator = r.peek();
                if (separator == ' ' or std.ascii.isAlphabetic(separator)) {
                    // 2 Jan 2020
                    r.blanks();
                    month = r.month() orelse return error.InvalidDatetimeFormat;
                    r.blanks();
                    const written = r.digits(&count);
                    if (count == 0) return error.InvalidDatetimeFormat;
                    day = first;
                    year = fullYear(written, count);
                } else {
                    if (separator != '-' and separator != '/' and separator != '.') {
                        if (r.at != r.text.len or first_count != 4) return error.InvalidDatetimeFormat;
                        // A year alone.
                        return .{ .us = temporal.dateOf(first, 1, 1) * temporal.usecs_per_day };
                    }
                    r.at += 1;
                    const named = r.month();
                    const second = if (named) |known| known else r.digits(&count);
                    if (named == null and count == 0) return error.InvalidDatetimeFormat;
                    if (r.peek() != separator) return error.InvalidDatetimeFormat;
                    r.at += 1;
                    const third = r.digits(&count);
                    if (count == 0) return error.InvalidDatetimeFormat;
                    if (first_count == 4) {
                        year = first;
                        month = second;
                        day = third;
                    } else if (named != null) {
                        day = first;
                        month = second;
                        year = fullYear(third, count);
                    } else switch (order) {
                        .mdy => {
                            month = first;
                            day = second;
                            year = fullYear(third, count);
                        },
                        .dmy => {
                            day = first;
                            month = second;
                            year = fullYear(third, count);
                        },
                        .ymd => if (count > 2) {
                            month = first;
                            day = second;
                            year = third;
                        } else {
                            year = fullYear(first, first_count);
                            month = second;
                            day = third;
                        },
                    }
                }
            }
        }
    }
    if (r.peek() == 'T' or r.peek() == 't') r.at += 1;
    r.blanks();
    if (std.ascii.isDigit(r.peek())) {
        var hours = r.digits(&count);
        var minutes: i64 = 0;
        var seconds: i64 = 0;
        var fraction: i64 = 0;
        if (r.peek() == ':') {
            r.at += 1;
            minutes = r.digits(&count);
            if (count == 0) return error.InvalidDatetimeFormat;
            if (r.peek() == ':') {
                r.at += 1;
                seconds = r.digits(&count);
                if (count == 0) return error.InvalidDatetimeFormat;
                if (r.peek() == '.' or r.peek() == ':') {
                    const thousandths = r.peek() == ':';
                    r.at += 1;
                    fraction = r.digits(&count);
                    if (count == 0) return error.InvalidDatetimeFormat;
                    if (thousandths) {
                        fraction *= 1000;
                    } else {
                        while (count < 7) : (count += 1) fraction *= 10;
                        while (count > 7) : (count -= 1) fraction = @divFloor(fraction, 10);
                        // Seven digits rounded to six.
                        fraction = @divFloor(fraction + 5, 10);
                    }
                }
            }
        } else if (r.peek() != ' ' and r.peek() != 'A' and r.peek() != 'P' and r.peek() != 'a' and r.peek() != 'p') return error.InvalidDatetimeFormat;
        r.blanks();
        const rest = r.text[r.at..];
        const morning = std.ascii.startsWithIgnoreCase(rest, "AM");
        if (morning or std.ascii.startsWithIgnoreCase(rest, "PM")) {
            if (hours < 1 or hours > 12) return error.InvalidDatetimeFormat;
            hours = @mod(hours, 12) + @as(i64, if (morning) 0 else 12);
            r.at += 2;
            r.blanks();
        }
        if (hours > 23 or minutes > 59 or seconds > 59) return error.InvalidDatetimeFormat;
        time = ((hours * 60 + minutes) * 60 + seconds) * temporal.usecs_per_second + fraction;
    }
    if (r.at < r.text.len) {
        offset = offsetText(r.text[r.at..]) orelse return error.InvalidDatetimeFormat;
    }
    if (year < 1 or year > 9999 or month < 1 or month > 12 or day < 1 or day > temporal.monthLength(year, month)) return error.InvalidDatetimeFormat;
    return .{ .us = temporal.dateOf(year, month, day) * temporal.usecs_per_day + time, .offset = offset };
}

fn writeDate(out: *Out, civil: temporal.Civil) Error!void {
    try out.print("{d:0>4}-{d:0>2}-{d:0>2}", .{ @as(u64, @intCast(civil.year)), @as(u64, @intCast(civil.month)), @as(u64, @intCast(civil.day)) });
}

fn writeOffset(out: *Out, minutes: i32) Error!void {
    const size_: u32 = @abs(minutes);
    try out.print("{s}{d:0>2}:{d:0>2}", .{ if (minutes < 0) "-" else "+", size_ / 60, size_ % 60 });
}

/// The ISO form the engine's types read.
fn writeMoment(out: *Out, moment: Moment) Error!void {
    const year = moment.civil().year;
    if (year < 1 or year > 9999) return error.DatetimeFieldOverflow;
    try writeDate(out, moment.civil());
    const time: u64 = @intCast(moment.time());
    try out.print(" {d:0>2}:{d:0>2}:{d:0>2}.{d:0>6}", .{ time / 3600000000, (time / 60000000) % 60, (time / 1000000) % 60, time % 1000000 });
    if (moment.offset) |minutes| try writeOffset(out, minutes);
}

fn stamp(out: *Out, moment: Moment) Error!HostValue {
    try writeMoment(out, moment);
    return .{ .text = out.slice() };
}

/// A result of the argument's own type: a time alone stays one.
fn stampAs(out: *Out, original: HostValue, moment: Moment) Error!HostValue {
    const text = if (original == .text) original.text else return stamp(out, moment);
    const only_time = text.len > 2 and text[2] == ':';
    if (!only_time) return stamp(out, moment);
    try writeMoment(out, moment);
    return .{ .text = out.slice()[11..] };
}

fn hour12(hour: u64) u64 {
    return if (hour % 12 == 0) 12 else hour % 12;
}

/// CONVERT(varchar, <date or time>, style).
fn momentText(out: *Out, moment: Moment, class: Class, style_in: ?i64) Error!void {
    const default: i64 = switch (class) {
        .datetime, .smalldatetime => 0,
        else => 121,
    };
    const style = style_in orelse default;
    const civil = moment.civil();
    const time: u64 = @intCast(moment.time());
    const year: u64 = @intCast(civil.year);
    const month: u64 = @intCast(civil.month);
    const day: u64 = @intCast(civil.day);
    const name = month_names[month - 1][0..3];
    const hour = time / 3600000000;
    const minute = (time / 60000000) % 60;
    const second = (time / 1000000) % 60;
    const milli = (time % 1000000) / 1000;
    const half = if (hour < 12) "AM" else "PM";
    const long = style >= 100;
    var year_text: [8]u8 = undefined;
    const shown_year = (if (long) std.fmt.bufPrint(&year_text, "{d:0>4}", .{year}) else std.fmt.bufPrint(&year_text, "{d:0>2}", .{year % 100})) catch return error.ProgramLimitExceeded;
    const with_time = class != .date;
    switch (style) {
        0, 100, 9, 109 => {
            if (class != .time) try out.print("{s} {d: >2} {d:0>4}", .{ name, day, year });
            if (!with_time) return;
            if (class != .time) try out.byte(' ');
            if (style == 0 or style == 100) return out.print("{d: >2}:{d:0>2}{s}", .{ hour12(hour), minute, half });
            try out.print("{d: >2}:{d:0>2}:{d:0>2}:{d:0>3}{s}", .{ hour12(hour), minute, second, milli, half });
        },
        1, 101 => try out.print("{d:0>2}/{d:0>2}/{s}", .{ month, day, shown_year }),
        2, 102 => try out.print("{s}.{d:0>2}.{d:0>2}", .{ shown_year, month, day }),
        3, 103 => try out.print("{d:0>2}/{d:0>2}/{s}", .{ day, month, shown_year }),
        4, 104 => try out.print("{d:0>2}.{d:0>2}.{s}", .{ day, month, shown_year }),
        5, 105 => try out.print("{d:0>2}-{d:0>2}-{s}", .{ day, month, shown_year }),
        6, 106 => try out.print("{d:0>2} {s} {s}", .{ day, name, shown_year }),
        7, 107 => try out.print("{s} {d:0>2}, {s}", .{ name, day, shown_year }),
        8, 24, 108 => try out.print("{d:0>2}:{d:0>2}:{d:0>2}", .{ hour, minute, second }),
        10, 110 => try out.print("{d:0>2}-{d:0>2}-{s}", .{ month, day, shown_year }),
        11, 111 => try out.print("{s}/{d:0>2}/{d:0>2}", .{ shown_year, month, day }),
        12, 112 => try out.print("{s}{d:0>2}{d:0>2}", .{ shown_year, month, day }),
        13, 113 => try out.print("{d:0>2} {s} {d:0>4} {d:0>2}:{d:0>2}:{d:0>2}:{d:0>3}", .{ day, name, year, hour, minute, second, milli }),
        14, 114 => try out.print("{d:0>2}:{d:0>2}:{d:0>2}:{d:0>3}", .{ hour, minute, second, milli }),
        23 => try writeDate(out, civil),
        20, 21, 25, 120, 121, 126, 127 => {
            const iso = style == 126 or style == 127;
            if (class != .time) try writeDate(out, civil);
            if (!with_time) return;
            if (class != .time) try out.byte(if (iso) 'T' else ' ');
            try out.print("{d:0>2}:{d:0>2}:{d:0>2}", .{ hour, minute, second });
            if (style != 20 and style != 120) switch (class) {
                .datetime, .smalldatetime => if (!iso or milli != 0) try out.print(".{d:0>3}", .{milli}),
                else => if (!iso or time % 1000000 != 0) try out.print(".{d:0>6}0", .{time % 1000000}),
            };
            if (class == .datetimeoffset) {
                if (style == 127) try out.byte('Z') else {
                    if (!iso) try out.byte(' ');
                    try writeOffset(out, moment.offset orelse 0);
                }
            } else if (style == 127) try out.byte('Z');
        },
        else => return error.InvalidParameterValue,
    }
}

// ---- text of a value -------------------------------------------------------

/// A binary floating-point number with `digits` significant digits, as
/// CONVERT writes it: 0.1, 123457, 1e+006.
fn writeFloat(out: *Out, number_: f64, digits: usize) Error!void {
    if (number_ == 0) return out.put("0");
    if (!std.math.isFinite(number_)) return error.NumericValueOutOfRange;
    if (number_ < 0) try out.byte('-');
    const magnitude = @abs(number_);
    var exponent: i32 = @intFromFloat(@floor(std.math.log10(magnitude)));
    const places: i32 = @intCast(digits);
    var scaled = @round(magnitude / std.math.pow(f64, 10, @floatFromInt(exponent - places + 1)));
    if (scaled >= std.math.pow(f64, 10, @floatFromInt(places))) {
        scaled = @round(scaled / 10);
        exponent += 1;
    }
    var buffer: [32]u8 = undefined;
    const written = std.fmt.bufPrint(&buffer, "{d}", .{@as(u64, @intFromFloat(scaled))}) catch return error.ProgramLimitExceeded;
    const kept = std.mem.trimEnd(u8, written, "0");
    if (exponent >= places or exponent < -5) {
        try out.byte(kept[0]);
        if (kept.len > 1) {
            try out.byte('.');
            try out.put(kept[1..]);
        }
        return out.print("e{s}{d:0>3}", .{ if (exponent < 0) "-" else "+", @abs(exponent) });
    }
    if (exponent < 0) {
        try out.put("0.");
        for (1..@intCast(-exponent)) |_| try out.byte('0');
        return out.put(kept);
    }
    const whole: usize = @intCast(exponent + 1);
    if (kept.len <= whole) {
        try out.put(kept);
        for (kept.len..whole) |_| try out.byte('0');
        return;
    }
    try out.put(kept[0..whole]);
    try out.byte('.');
    try out.put(kept[whole..]);
}

/// d.ddde+xxx with `digits` digits.
fn writeScientific(out: *Out, number_: f64, digits: usize) Error!void {
    var magnitude = @abs(number_);
    var exponent: i32 = 0;
    if (magnitude != 0) {
        exponent = @intFromFloat(@floor(std.math.log10(magnitude)));
        magnitude /= std.math.pow(f64, 10, @floatFromInt(exponent));
    }
    var scaled = @round(magnitude * std.math.pow(f64, 10, @floatFromInt(digits - 1)));
    if (scaled >= std.math.pow(f64, 10, @floatFromInt(digits))) {
        scaled = @round(scaled / 10);
        exponent += 1;
    }
    var buffer: [32]u8 = undefined;
    const written = std.fmt.bufPrint(&buffer, "{d}", .{@as(u64, @intFromFloat(scaled))}) catch return error.ProgramLimitExceeded;
    if (number_ < 0) try out.byte('-');
    try out.byte(written[0]);
    try out.byte('.');
    try out.put(written[1..]);
    for (written.len..@max(written.len, digits)) |_| try out.byte('0');
    try out.print("e{s}{d:0>3}", .{ if (exponent < 0) "-" else "+", @abs(exponent) });
}

fn convertText(out: *Out, arg: HostValue, class: Class, style: ?i64) Error!void {
    var buffer: [64]u8 = undefined;
    switch (class) {
        .bit => try out.byte(if (try integer(arg) != 0) '1' else '0'),
        .date, .time, .datetime, .smalldatetime, .datetime2, .datetimeoffset => try momentText(out, try momentOf(arg, .mdy), class, style),
        .money => {
            var decimal = try Decimal.of(arg, &buffer);
            const places: usize = if (style == 2 or style == 126) 4 else 2;
            decimal.round(places);
            try decimal.write(out, places, style == 1);
        },
        .float, .real => {
            const real = try number(arg);
            switch (style orelse 0) {
                0 => try writeFloat(out, real, 6),
                1 => try writeScientific(out, real, 8),
                2 => try writeScientific(out, real, 16),
                3 => try writeScientific(out, real, 17),
                else => return error.InvalidParameterValue,
            }
        },
        .uniqueidentifier => for (try textOf(arg, &buffer)) |byte| try out.byte(std.ascii.toUpper(byte)),
        .binary => {
            const bytes = if (arg == .bytes) arg.bytes else try textOf(arg, &buffer);
            switch (style orelse 0) {
                1, 2 => {
                    if (style == 1) try out.put("0x");
                    for (bytes) |byte| try out.print("{X:0>2}", .{byte});
                },
                0 => {
                    // The bytes read as nvarchar's: UTF-16.
                    if (bytes.len % 2 != 0) return error.InvalidTextRepresentation;
                    var at: usize = 0;
                    while (at < bytes.len) {
                        var cp: u21 = @as(u21, bytes[at]) | (@as(u21, bytes[at + 1]) << 8);
                        at += 2;
                        if (cp >= 0xd800 and cp < 0xdc00 and at + 1 < bytes.len) {
                            const low = @as(u21, bytes[at]) | (@as(u21, bytes[at + 1]) << 8);
                            at += 2;
                            cp = 0x10000 + ((cp - 0xd800) << 10) + (low -% 0xdc00);
                        }
                        var encoded: [4]u8 = undefined;
                        const length = std.unicode.utf8Encode(cp, &encoded) catch return error.InvalidTextRepresentation;
                        try out.put(encoded[0..length]);
                    }
                },
                else => return error.InvalidParameterValue,
            }
        },
        else => try out.put(try textOf(arg, &buffer)),
    }
}

// ---- decimal text ----------------------------------------------------------

/// A number as its digits, for the functions that lay digits out.
const Decimal = struct {
    negative: bool = false,
    digits: [160]u8 = undefined,
    /// Digits before the point, and all of them.
    whole: usize = 0,
    len: usize = 0,

    fn of(arg: HostValue, buffer: *[64]u8) Error!Decimal {
        var out: Decimal = .{};
        var text: []const u8 = undefined;
        if (arg == .float) {
            if (@abs(arg.float) >= 1e18) return error.NumericValueOutOfRange;
            text = std.fmt.bufPrint(buffer, "{d:.15}", .{arg.float}) catch return error.NumericValueOutOfRange;
        } else text = std.mem.trim(u8, try textOf(arg, buffer), " ");
        if (text.len != 0 and (text[0] == '-' or text[0] == '+')) {
            out.negative = text[0] == '-';
            text = text[1..];
        }
        var point = false;
        for (text) |byte| {
            if (byte == '.' and !point) {
                point = true;
                continue;
            }
            if (!std.ascii.isDigit(byte)) return error.InvalidTextRepresentation;
            if (out.len == 0 and byte == '0' and !point) continue;
            if (out.len == out.digits.len) return error.NumericValueOutOfRange;
            out.digits[out.len] = byte;
            out.len += 1;
            if (!point) out.whole += 1;
        }
        return out;
    }

    /// Half away from zero, at `places` digits after the point.
    fn round(self: *Decimal, places: usize) void {
        const kept = self.whole + places;
        if (kept >= self.len) return;
        const up = self.digits[kept] >= '5';
        self.len = kept;
        if (!up) return;
        var at = kept;
        while (at != 0) {
            at -= 1;
            if (self.digits[at] != '9') {
                self.digits[at] += 1;
                return;
            }
            self.digits[at] = '0';
        }
        // 99.9 becomes 100: one digit more before the point.
        std.mem.copyBackwards(u8, self.digits[1 .. self.len + 1], self.digits[0..self.len]);
        self.digits[0] = '1';
        self.len += 1;
        self.whole += 1;
    }

    fn isZero(self: *const Decimal) bool {
        for (self.digits[0..self.len]) |digit| if (digit != '0') return false;
        return true;
    }

    fn write(self: *const Decimal, out: *Out, places: usize, grouped: bool) Error!void {
        if (self.negative and !self.isZero()) try out.byte('-');
        if (self.whole == 0) try out.byte('0');
        for (0..self.whole) |index| {
            if (grouped and index != 0 and (self.whole - index) % 3 == 0) try out.byte(',');
            try out.byte(self.digits[index]);
        }
        if (places == 0) return;
        try out.byte('.');
        for (0..places) |index| try out.byte(if (self.whole + index < self.len) self.digits[self.whole + index] else '0');
    }
};

// ---- FORMAT ----------------------------------------------------------------

fn formatNumber(out: *Out, arg: HostValue, form: []const u8) Error!void {
    var buffer: [64]u8 = undefined;
    var decimal = try Decimal.of(arg, &buffer);
    const standard = form.len != 0 and std.ascii.isAlphabetic(form[0]) and form.len <= 3;
    if (standard) {
        const places: ?usize = if (form.len == 1) null else std.fmt.parseInt(usize, form[1..], 10) catch return error.InvalidParameterValue;
        switch (std.ascii.toUpper(form[0])) {
            'N', 'F' => {
                decimal.round(places orelse 2);
                return decimal.write(out, places orelse 2, std.ascii.toUpper(form[0]) == 'N');
            },
            'C' => {
                decimal.round(places orelse 2);
                const negative = decimal.negative and !decimal.isZero();
                decimal.negative = false;
                if (negative) try out.byte('(');
                try out.byte('$');
                try decimal.write(out, places orelse 2, true);
                if (negative) try out.byte(')');
                return;
            },
            'P' => {
                // A hundred times: the point moves two digits.
                while (decimal.len < decimal.whole + 2) : (decimal.len += 1) decimal.digits[decimal.len] = '0';
                decimal.whole += 2;
                while (decimal.whole > 1 and decimal.digits[0] == '0') {
                    std.mem.copyForwards(u8, decimal.digits[0 .. decimal.len - 1], decimal.digits[1..decimal.len]);
                    decimal.len -= 1;
                    decimal.whole -= 1;
                }
                decimal.round(places orelse 2);
                try decimal.write(out, places orelse 2, true);
                return out.put("%");
            },
            'D' => {
                if (arg != .integer) return error.InvalidParameterValue;
                if (decimal.negative) try out.byte('-');
                for (@max(decimal.whole, 1)..@max(places orelse 1, decimal.whole, 1)) |_| try out.byte('0');
                decimal.negative = false;
                return decimal.write(out, 0, false);
            },
            'X' => {
                if (arg != .integer) return error.InvalidParameterValue;
                const bits: u64 = @bitCast(arg.integer);
                var hex: [16]u8 = undefined;
                const text = std.fmt.bufPrint(&hex, "{X}", .{bits}) catch return error.ProgramLimitExceeded;
                for (text.len..@max(text.len, places orelse 1)) |_| try out.byte('0');
                for (text) |byte| try out.byte(if (form[0] == 'x') std.ascii.toLower(byte) else byte);
                return;
            },
            'G' => return out.put(try textOf(arg, &buffer)),
            else => return error.InvalidParameterValue,
        }
    }
    // A custom form: 0 and # place digits, "," groups, "." is the point, %
    // is a percentage; other text stands for itself.
    if (std.mem.indexOfScalar(u8, form, ';') != null) return error.UnsupportedStatement;
    const first = std.mem.indexOfAny(u8, form, "0#.") orelse return out.put(form);
    const last = std.mem.lastIndexOfAny(u8, form, "0#.").?;
    const body = form[first .. last + 1];
    const point = std.mem.indexOfScalar(u8, body, '.') orelse body.len;
    var least: usize = 0;
    for (body[0..point]) |byte| least += @intFromBool(byte == '0');
    const grouped = std.mem.indexOfScalar(u8, body[0..point], ',') != null;
    var most_places: usize = 0;
    var least_places: usize = 0;
    if (point < body.len) for (body[point + 1 ..]) |byte| {
        if (byte != '0' and byte != '#') continue;
        most_places += 1;
        if (byte == '0') least_places = most_places;
    };
    if (std.mem.indexOfScalar(u8, form, '%') != null) {
        while (decimal.len < decimal.whole + 2) : (decimal.len += 1) decimal.digits[decimal.len] = '0';
        decimal.whole += 2;
    }
    decimal.round(most_places);
    if (decimal.negative and !decimal.isZero()) try out.byte('-');
    try out.put(form[0..first]);
    var skip: usize = 0;
    while (skip < decimal.whole and decimal.digits[skip] == '0') skip += 1;
    const shown = decimal.whole - skip;
    const width = @max(shown, least);
    for (0..width) |index| {
        if (grouped and index != 0 and (width - index) % 3 == 0) try out.byte(',');
        try out.byte(if (index < width - shown) '0' else decimal.digits[skip + index - (width - shown)]);
    }
    var places = most_places;
    while (places > least_places) : (places -= 1) {
        const at = decimal.whole + places - 1;
        if (at < decimal.len and decimal.digits[at] != '0') break;
    }
    if (places != 0) {
        try out.byte('.');
        for (0..places) |index| try out.byte(if (decimal.whole + index < decimal.len) decimal.digits[decimal.whole + index] else '0');
    }
    try out.put(form[last + 1 ..]);
}

/// .NET's date forms for en-US, standard (one letter) and custom.
fn formatMoment(out: *Out, moment: Moment, form_in: []const u8) Error!void {
    var form = form_in;
    if (form.len == 1) form = switch (form[0]) {
        'd' => "M/d/yyyy",
        'D' => "dddd, MMMM d, yyyy",
        't' => "h:mm tt",
        'T' => "h:mm:ss tt",
        'f' => "dddd, MMMM d, yyyy h:mm tt",
        'F' => "dddd, MMMM d, yyyy h:mm:ss tt",
        'g' => "M/d/yyyy h:mm tt",
        'G' => "M/d/yyyy h:mm:ss tt",
        'm', 'M' => "MMMM d",
        'y', 'Y' => "MMMM yyyy",
        's' => "yyyy-MM-ddTHH:mm:ss",
        'u' => "yyyy-MM-dd HH:mm:ssZ",
        'o', 'O' => "yyyy-MM-ddTHH:mm:ss.fffffff",
        else => return error.InvalidParameterValue,
    };
    const civil = moment.civil();
    const time: u64 = @intCast(moment.time());
    const hour = time / 3600000000;
    var at: usize = 0;
    while (at < form.len) {
        const letter = form[at];
        if (letter == '\'' or letter == '"') {
            const end = std.mem.indexOfScalarPos(u8, form, at + 1, letter) orelse return error.InvalidParameterValue;
            try out.put(form[at + 1 .. end]);
            at = end + 1;
            continue;
        }
        if (letter == '\\' and at + 1 < form.len) {
            try out.byte(form[at + 1]);
            at += 2;
            continue;
        }
        var count: usize = 1;
        while (at + count < form.len and form[at + count] == letter) count += 1;
        at += count;
        const day: u64 = @intCast(civil.day);
        const month: usize = @intCast(civil.month);
        const plain: u64 = switch (letter) {
            'y' => {
                const year: u64 = @intCast(civil.year);
                if (count <= 2) try out.print("{d:0>2}", .{year % 100}) else try out.print("{d:0>4}", .{year});
                continue;
            },
            'M' => if (count >= 3) {
                try out.put(if (count == 3) month_names[month - 1][0..3] else month_names[month - 1]);
                continue;
            } else @intCast(month),
            'd' => if (count >= 3) {
                const name = day_names[@intCast(weekday(moment.days()) - 1)];
                try out.put(if (count == 3) name[0..3] else name);
                continue;
            } else day,
            'H' => hour,
            'h' => hour12(hour),
            'm' => (time / 60000000) % 60,
            's' => (time / 1000000) % 60,
            'f', 'F' => {
                if (count > 7) return error.InvalidParameterValue;
                var digits: [8]u8 = undefined;
                const text = std.fmt.bufPrint(&digits, "{d:0>6}0", .{time % 1000000}) catch return error.ProgramLimitExceeded;
                try out.put(text[0..count]);
                continue;
            },
            't' => {
                const half = if (hour < 12) "AM" else "PM";
                try out.put(if (count == 1) half[0..1] else half);
                continue;
            },
            'z', 'K' => {
                try writeOffset(out, moment.offset orelse 0);
                continue;
            },
            else => {
                for (0..count) |_| try out.byte(letter);
                continue;
            },
        };
        if (count == 1) try out.print("{d}", .{plain}) else try out.print("{d:0>2}", .{plain});
    }
}

// ---- TRY_CONVERT -----------------------------------------------------------

/// Writes the text the engine's type reads when `text` is a value of
/// `kind`; false (or an error) when it is not.
fn attempt(out: *Out, source: []const u8, kind: tsql_types.Kind, precision: i64, scale: i64, style: i64) Error!bool {
    const text = std.mem.trim(u8, source, " \t\r\n");
    switch (kind) {
        .bit => {
            if (std.ascii.eqlIgnoreCase(text, "true")) {
                try out.put("true");
                return true;
            }
            if (std.ascii.eqlIgnoreCase(text, "false") or text.len == 0) {
                try out.put("false");
                return true;
            }
            const whole = std.fmt.parseInt(i64, text, 10) catch return false;
            try out.put(if (whole != 0) "true" else "false");
            return true;
        },
        .tinyint, .smallint, .int, .bigint => {
            if (std.mem.indexOfScalar(u8, text, '_') != null) return false;
            const whole = if (text.len == 0) 0 else std.fmt.parseInt(i64, text, 10) catch return false;
            const low: i64 = switch (kind) {
                .tinyint => 0,
                .smallint => -32768,
                .int => -2147483648,
                else => std.math.minInt(i64),
            };
            const high: i64 = switch (kind) {
                .tinyint => 255,
                .smallint => 32767,
                .int => 2147483647,
                else => std.math.maxInt(i64),
            };
            if (whole < low or whole > high) return false;
            try out.print("{d}", .{whole});
            return true;
        },
        .decimal, .numeric, .money, .smallmoney => {
            const money = kind == .money or kind == .smallmoney;
            var plain: [64]u8 = undefined;
            var used: usize = 0;
            for (text) |byte| {
                if (money and (byte == '$' or byte == ',')) continue;
                if (used == plain.len) return false;
                plain[used] = byte;
                used += 1;
            }
            if (used == 0) return false;
            var buffer: [64]u8 = undefined;
            var decimal = Decimal.of(.{ .text = plain[0..used] }, &buffer) catch return false;
            const places: usize = if (money) 4 else @intCast(std.math.clamp(scale, 0, 38));
            const limit: usize = if (kind == .smallmoney) 6 else if (money) 15 else @intCast(std.math.clamp(precision - scale, 0, 38));
            decimal.round(places);
            if (decimal.whole > limit) return false;
            try decimal.write(out, places, false);
            return true;
        },
        .float, .real => {
            for (text) |byte| switch (byte) {
                '0'...'9', '+', '-', '.', 'e', 'E' => {},
                else => return false,
            };
            const real = std.fmt.parseFloat(f64, text) catch return false;
            if (!std.math.isFinite(real)) return false;
            try out.put(text);
            return true;
        },
        .date, .time, .datetime, .smalldatetime, .datetime2, .datetimeoffset => {
            const moment = try parseMoment(text, orderOf(style));
            if ((kind == .datetime or kind == .smalldatetime) and (moment.offset != null or moment.civil().year < 1753)) return false;
            try writeMoment(out, moment);
            if (kind == .time) {
                const written = out.slice();
                std.mem.copyForwards(u8, out.bytes[0 .. written.len - 11], out.bytes[11..written.len]);
                out.len -= 11;
            }
            return true;
        },
        .uniqueidentifier => {
            const plain = if (text.len == 38 and text[0] == '{' and text[37] == '}') text[1..37] else text;
            if (plain.len < 36) return false;
            for (plain[0..36], 0..) |byte, index| {
                const dash = index == 8 or index == 13 or index == 18 or index == 23;
                if (if (dash) byte != '-' else !std.ascii.isHex(byte)) return false;
            }
            try out.put(plain[0..36]);
            return true;
        },
        .char, .varchar, .nchar, .nvarchar, .text, .ntext, .sysname => {
            try out.put(source);
            return true;
        },
        .xml => {
            try out.put(source);
            return true;
        },
        .binary, .varbinary, .image, .rowversion => return error.UnsupportedStatement,
    }
}
