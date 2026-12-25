//! to_tsvector(json | jsonb) and json[b]_to_tsvector (Layer 0, json
//! lane), after jsonfuncs.c iterate_json_values / iterate_jsonb_values and
//! to_tsany.c add_to_tsvector: the chosen JSON items, in document order,
//! each parsed as text into one vector with a position break after every
//! item that gave words.
const std = @import("std");
const types = @import("types.sig");
const numeric = @import("numeric.sig");
const messages = @import("messages.sig");
const jsonb = @import("jsonb.sig");
const Error = types.Error;

/// parse_jsonb_index_flags bits.
pub const key: u8 = 0x01;
pub const string: u8 = 0x02;
pub const number: u8 = 0x04;
pub const boolean: u8 = 0x08;
pub const all: u8 = key | string | number | boolean;

const flag_hint = "Possible values are: \"string\", \"numeric\", \"boolean\", \"key\", and \"all\".";

fn fail(report: ?*messages.Report, comptime format: []const u8, args: anytype, hint: bool) Error {
    if (report) |r| {
        const builder = r.begin(error.InvalidParameterValue).message(format, args);
        if (hint) _ = builder.hint(flag_hint, .{});
    }
    return error.InvalidParameterValue;
}

fn flagOf(text: []const u8) ?u8 {
    if (std.ascii.eqlIgnoreCase(text, "all")) return all;
    if (std.ascii.eqlIgnoreCase(text, "key")) return key;
    if (std.ascii.eqlIgnoreCase(text, "string")) return string;
    if (std.ascii.eqlIgnoreCase(text, "numeric")) return number;
    if (std.ascii.eqlIgnoreCase(text, "boolean")) return boolean;
    return null;
}

/// parse_jsonb_index_flags over a jsonb flags document: a string or an
/// array of strings (22023 otherwise).
pub fn parseFlags(bytes: []const u8, report: ?*messages.Report) Error!u8 {
    const tag: jsonb.Tag = @enumFromInt(bytes[0]);
    switch (tag) {
        .object => return fail(report, "wrong flag type, only arrays and scalars are allowed", .{}, false),
        .array => {
            var flags: u8 = 0;
            var members = jsonb.Members.init(bytes, 0);
            while (members.next()) |member| flags |= try oneFlag(bytes, member.value, report);
            return flags;
        },
        else => return oneFlag(bytes, 0, report),
    }
}

fn oneFlag(bytes: []const u8, at: usize, report: ?*messages.Report) Error!u8 {
    const tag: jsonb.Tag = @enumFromInt(bytes[at]);
    if (tag == .array or tag == .object) return error.InternalError;
    if (tag != .string) return fail(report, "flag array element is not a string", .{}, true);
    const text = jsonb.stringAt(bytes, at);
    return flagOf(text) orelse fail(report, "wrong flag in flag array: \"{s}\"", .{text}, true);
}

pub fn Walk(comptime TS: type, comptime digits: usize, comptime depth_limit: usize) type {
    const N = numeric.Ops(digits);
    return struct {
        pub const State = struct {
            vector: *TS.Vector,
            position: usize = 0,
            config: @import("text_search.sig").Config,
            control: ?*types.ExecutionControl,
            flags: u8,

            fn add(self: *State, text: []const u8) Error!void {
                try TS.addElement(text, self.vector, self.control, self.config, &self.position);
            }
        };

        /// iterate_jsonb_values: keys, then values, in storage order.
        pub fn jsonbValues(state: *State, bytes: []const u8, at: usize, depth: usize) Error!void {
            if (depth > depth_limit) return error.StatementTooComplex;
            if (state.control) |c| try c.checkpoint();
            const tag: jsonb.Tag = @enumFromInt(bytes[at]);
            switch (tag) {
                .array, .object => {
                    var members = jsonb.Members.init(bytes, at);
                    while (members.next()) |member| {
                        if (tag == .object and state.flags & key != 0) try state.add(member.key);
                        try jsonbValues(state, bytes, member.value, depth + 1);
                    }
                },
                .string => if (state.flags & string != 0) try state.add(jsonb.stringAt(bytes, at)),
                .number => if (state.flags & number != 0) {
                    const value = jsonb.numberAt(bytes, at);
                    if (value.long) return longNumber(state, &value);
                    var buffer: [numeric.format_bytes]u8 = undefined;
                    try state.add(try N.format(&value, &buffer));
                },
                .true_value => if (state.flags & boolean != 0) try state.add("true"),
                .false_value => if (state.flags & boolean != 0) try state.add("false"),
                .null_value => {},
            }
        }

        noinline fn longNumber(state: *State, value: *const numeric.Numeric) Error!void {
            var buffer: [4096]u8 = undefined;
            try state.add(try N.format(value, &buffer));
        }

        /// iterate_json_values over (valid) json text: object keys, string,
        /// number and boolean tokens as their flags ask; strings de-escaped.
        pub fn jsonValues(state: *State, text: []const u8) Error!void {
            var at: usize = 0;
            var buffer: [TS.text_capacity]u8 = undefined;
            while (at < text.len) {
                if (state.control) |c| try c.checkpoint();
                const c = text[at];
                switch (c) {
                    ' ', '\t', '\n', '\r', '{', '}', '[', ']', ',', ':' => at += 1,
                    '"' => {
                        var used: usize = 0;
                        at = try unescape(text, at, &buffer, &used);
                        var probe = at;
                        while (probe < text.len and (text[probe] == ' ' or text[probe] == '\t' or text[probe] == '\n' or text[probe] == '\r')) probe += 1;
                        const is_key = probe < text.len and text[probe] == ':';
                        if (state.flags & (if (is_key) key else string) != 0) try state.add(buffer[0..used]);
                    },
                    else => {
                        var end = at;
                        while (end < text.len and std.mem.indexOfScalar(u8, " \t\n\r{}[],:\"", text[end]) == null) end += 1;
                        const token = text[at..end];
                        at = @max(end, at + 1);
                        if (std.mem.eql(u8, token, "true") or std.mem.eql(u8, token, "false")) {
                            if (state.flags & boolean != 0) try state.add(token);
                        } else if (!std.mem.eql(u8, token, "null")) {
                            if (state.flags & number != 0) try state.add(token);
                        }
                    },
                }
            }
        }

        /// The de-escaped bytes of the string token at `at`; the index
        /// after its closing quote.
        fn unescape(text: []const u8, start: usize, out: []u8, used: *usize) Error!usize {
            var at = start + 1;
            while (at < text.len and text[at] != '"') {
                var byte = text[at];
                if (byte == '\\' and at + 1 < text.len) {
                    at += 1;
                    byte = switch (text[at]) {
                        'b' => 0x08,
                        'f' => 0x0c,
                        'n' => '\n',
                        'r' => '\r',
                        't' => '\t',
                        'u' => {
                            var code: u21 = 0;
                            if (at + 4 >= text.len) return error.InvalidTextRepresentation;
                            code = std.fmt.parseInt(u16, text[at + 1 ..][0..4], 16) catch return error.InvalidTextRepresentation;
                            at += 5;
                            // A surrogate pair is one code point.
                            if (code >= 0xd800 and code < 0xdc00 and at + 5 < text.len and text[at] == '\\' and text[at + 1] == 'u') {
                                const low = std.fmt.parseInt(u16, text[at + 2 ..][0..4], 16) catch return error.InvalidTextRepresentation;
                                if (low >= 0xdc00 and low < 0xe000) {
                                    code = 0x10000 + ((code - 0xd800) << 10) + (low - 0xdc00);
                                    at += 6;
                                }
                            }
                            var encoded: [4]u8 = undefined;
                            const length = std.unicode.utf8Encode(code, &encoded) catch return error.UntranslatableCharacter;
                            if (length > out.len - used.*) return error.TextCapacity;
                            @memcpy(out[used.*..][0..length], encoded[0..length]);
                            used.* += length;
                            continue;
                        },
                        else => |escaped| escaped,
                    };
                }
                if (used.* == out.len) return error.TextCapacity;
                out[used.*] = byte;
                used.* += 1;
                at += 1;
            }
            return @min(at + 1, text.len);
        }
    };
}
