//! Range text input and output and constructors (Layer 0), after
//! rangetypes.c range_parse/range_bound_escape/range_constructor3.
//!
//! range_in: optional whitespace, then `empty` (any case) or a bracket or
//! parenthesis, the lower bound, a comma, the upper bound and the closing
//! bracket or parenthesis. An empty bound is infinite; a bound may be
//! double-quoted ("" inside quotes is a quote) and a backslash escapes the
//! next byte. Malformed text is 22P02. The bounds go through the subtype's
//! input function, then make_range validates and canonicalizes.
//! range_out quotes a bound that is empty or contains `"`, `\`, `(`, `)`,
//! `[`, `]`, `,` or whitespace, doubling `"` and `\` inside the quotes.
const std = @import("std");
const types = @import("types.sig");
const range = @import("range.sig");
const messages = @import("messages.sig");
const Error = types.Error;
const Type = types.Type;

pub fn RangeText(comptime config: types.Config, comptime Io: type) type {
    const V = types.Values(config);
    const R = V.Ranges;
    return struct {
        fn space(byte: u8) bool {
            return byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r' or byte == 0x0b or byte == 0x0c;
        }

        fn subtypeOf(range_type: Type) Error!Type {
            return types.rangeSubtype(range_type) orelse error.UndefinedFunction;
        }

        /// range_parse_bound: the bound text into `out`; null when infinite.
        fn bound(input: []const u8, at: *usize, out: *V.Text) Error!?[]const u8 {
            if (at.* == input.len) return error.InvalidTextRepresentation;
            const first = input[at.*];
            if (first == ',' or first == ')' or first == ']') return null;
            // A bound longer than a cell and without quotes is read where it is.
            const end = std.mem.indexOfAnyPos(u8, input, at.*, ",)]\\\"") orelse input.len;
            if (end - at.* > config.text_bytes and end < input.len and input[end] != '\\' and input[end] != '"') {
                defer at.* = end;
                return input[at.*..end];
            }
            out.len = 0;
            var quoted = false;
            while (true) {
                if (at.* == input.len) return error.InvalidTextRepresentation;
                const c = input[at.*];
                if (!quoted and (c == ',' or c == ')' or c == ']')) break;
                at.* += 1;
                var kept: ?u8 = c;
                if (c == '\\') {
                    if (at.* == input.len) return error.InvalidTextRepresentation;
                    kept = input[at.*];
                    at.* += 1;
                } else if (c == '"') {
                    kept = null;
                    if (!quoted) {
                        quoted = true;
                    } else if (at.* < input.len and input[at.*] == '"') {
                        // A doubled quote inside quotes.
                        kept = '"';
                        at.* += 1;
                    } else quoted = false;
                }
                if (kept) |byte| {
                    if (out.len == config.text_bytes) return error.TextCapacity;
                    out.bytes[out.len] = byte;
                    out.len += 1;
                }
            }
            return out.slice();
        }

        /// range_in for `range_type`; `typmod`: a user range type's OID,
        /// which names the row type of composite bounds.
        pub fn parse(range_type: Type, typmod: i32, input: []const u8, session: *const Io.SessionValues) Error!V.Cell {
            const subtype = try subtypeOf(range_type);
            const data_subtype = types.dataTypeOf(subtype);
            const bound_typmod = Io.rangeBoundTypmod(range_type, typmod, session);
            var at: usize = 0;
            while (at < input.len and space(input[at])) at += 1;
            if (input.len - at >= 5 and types.keyword(input[at..][0..5], "empty")) {
                at += 5;
                while (at < input.len and space(input[at])) at += 1;
                if (at != input.len) return malformed(session, input, "Junk after \"empty\" key word.");
                return encoded(&.{ .subtype = data_subtype, .empty = true });
            }
            if (at == input.len or (input[at] != '[' and input[at] != '(')) return malformed(session, input, "Missing left parenthesis or bracket.");
            var lower: R.Bound = .{ .lower = true, .inclusive = input[at] == '[' };
            at += 1;
            var text: V.Text = .{};
            if (try boundIn(session, input, &at, &text)) |bytes| {
                lower.value = Io.parse(subtype, bound_typmod, bytes, session) catch |err| return Io.fieldInputFailure(session, err, subtype, bytes);
                lower.infinite = false;
            }
            if (at == input.len or input[at] != ',') return malformed(session, input, "Missing comma after lower bound.");
            at += 1;
            var upper: R.Bound = .{ .lower = false };
            if (try boundIn(session, input, &at, &text)) |bytes| {
                upper.value = Io.parse(subtype, bound_typmod, bytes, session) catch |err| return Io.fieldInputFailure(session, err, subtype, bytes);
                upper.infinite = false;
            }
            if (at == input.len or (input[at] != ']' and input[at] != ')')) return malformed(session, input, "Too many commas.");
            upper.inclusive = input[at] == ']';
            at += 1;
            while (at < input.len and space(input[at])) at += 1;
            if (at != input.len) return malformed(session, input, "Junk after right parenthesis or bracket.");
            const made = R.make(data_subtype, lower, upper, false) catch |err| return makeFailure(session, err, subtype);
            return encodedIn(&made, session);
        }

        /// range_parse_bound, whose only syntax error is the end of input.
        fn boundIn(session: *const Io.SessionValues, input: []const u8, at: *usize, out: *V.Text) Error!?[]const u8 {
            return bound(input, at, out) catch |err| {
                if (err != error.InvalidTextRepresentation) return err;
                return malformed(session, input, "Unexpected end of input.");
            };
        }

        /// range_parse's 22P02: `malformed range literal: "x"` and why.
        noinline fn malformed(session: *const Io.SessionValues, input: []const u8, detail: []const u8) Error {
            const report = session.report orelse return error.InvalidTextRepresentation;
            _ = report.begin(error.InvalidTextRepresentation).message("malformed range literal: \"{s}\"", .{input});
            report.print(.detail, "{s}", .{detail});
            return error.InvalidTextRepresentation;
        }

        /// make_range's checks: bounds out of order (22000), or a
        /// canonical bound past the subtype's range (date_pli's 22008).
        noinline fn makeFailure(session: *const Io.SessionValues, err: Error, subtype: Type) Error {
            const report = session.report orelse return err;
            switch (err) {
                error.DataException => _ = report.begin(err).message("range lower bound must be less than or equal to range upper bound", .{}),
                error.DatetimeFieldOverflow => if (subtype == .date) {
                    _ = report.begin(err).message("date out of range", .{});
                },
                else => {},
            }
            return err;
        }

        pub fn encoded(value: *const R.Range) Error!V.Cell {
            var out: V.Text = .{};
            try R.encode(value, &out);
            return .{ .range = out };
        }

        /// encoded(), out of line in the statement value region when the
        /// bounds outgrow a cell (round 18, types lane).
        pub fn encodedIn(value: *const R.Range, session: *const Io.SessionValues) Error!V.Cell {
            return .{ .range = try Io.rangeTextIn(value, session) };
        }

        /// range_constructor2/3: NULL bounds are infinite; `flags` is one of
        /// `[)`, `[]`, `(]`, `()` (42601 otherwise).
        pub fn construct(range_type: Type, lower_value: *const V.Cell, upper_value: *const V.Cell, flags: []const u8, session: *const Io.SessionValues) Error!V.Cell {
            const subtype = types.dataTypeOf(try subtypeOf(range_type));
            if (flags.len != 2 or (flags[0] != '[' and flags[0] != '(') or (flags[1] != ']' and flags[1] != ')')) return error.Syntax;
            var lower: R.Bound = .{ .lower = true, .inclusive = flags[0] == '[' };
            var upper: R.Bound = .{ .lower = false, .inclusive = flags[1] == ']' };
            if (lower_value.* != .null_value) {
                lower.value = lower_value.*;
                lower.infinite = false;
            }
            if (upper_value.* != .null_value) {
                upper.value = upper_value.*;
                upper.infinite = false;
            }
            const made = try R.make(subtype, lower, upper, false);
            return encodedIn(&made, session);
        }

        const Out = struct {
            buffer: []u8,
            len: usize = 0,
            fn byte(self: *Out, value: u8) Error!void {
                if (self.len == self.buffer.len) return error.TextCapacity;
                self.buffer[self.len] = value;
                self.len += 1;
            }
        };

        fn escaped(out: *Out, text: []const u8) Error!void {
            var quote = text.len == 0;
            for (text) |c| {
                if (c == '"' or c == '\\' or c == '(' or c == ')' or c == '[' or c == ']' or c == ',' or space(c)) quote = true;
            }
            if (quote) try out.byte('"');
            for (text) |c| {
                if (c == '"' or c == '\\') try out.byte(c);
                try out.byte(c);
            }
            if (quote) try out.byte('"');
        }

        /// One bound's text. A long value (out of line) formats into the
        /// free end of the output and is quoted below it.
        fn boundOut(out: *Out, cell: *const V.Cell, session: *const Io.SessionValues) Error!void {
            if (V.outOfLine(cell) != null) {
                const text = try Io.format(cell, false, session, out.buffer[out.len..]);
                if (cell.* == .numeric) {
                    // Digits never need quotes: they are in place.
                    out.len += text.len;
                    return;
                }
                const whole = out.buffer;
                const tail = whole[whole.len - text.len ..];
                std.mem.copyBackwards(u8, tail, text);
                out.buffer = whole[0 .. whole.len - text.len];
                defer out.buffer = whole;
                return escaped(out, tail);
            }
            var element: [Io.format_bytes]u8 = undefined;
            try escaped(out, try Io.format(cell, false, session, &element));
        }

        /// range_out into `buffer`.
        pub fn format(bytes: []const u8, session: *const Io.SessionValues, buffer: []u8) Error![]const u8 {
            const value = R.decode(bytes);
            var out: Out = .{ .buffer = buffer };
            if (value.empty) {
                for ("empty") |c| try out.byte(c);
                return buffer[0..out.len];
            }
            try out.byte(if (value.lower.inclusive) '[' else '(');
            if (!value.lower.infinite) try boundOut(&out, &value.lower.value, session);
            try out.byte(',');
            if (!value.upper.infinite) try boundOut(&out, &value.upper.value, session);
            try out.byte(if (value.upper.inclusive) ']' else ')');
            return buffer[0..out.len];
        }
    };
}
