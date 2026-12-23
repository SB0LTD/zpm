//! array_in's structural checks (Layer 0), ported from PostgreSQL 17's
//! arrayfuncs.c ReadArrayDimensions / ReadArrayStr / ReadArrayToken: which
//! "malformed array literal" detail, or bound error, a rejected array
//! input gets. Element values are not read here: the caller's element
//! input describes its own failures first, as InputFunctionCallSafe does.
const std = @import("std");

pub const max_dims = 6;

pub const Failure = union(enum) {
    none,
    /// malformed array literal: "<input>" with this DETAIL.
    malformed: []const u8,
    /// A message of its own (bounds, limits), no DETAIL.
    bounds: Bound,
};

pub const Bound = union(enum) {
    lower_above_upper,
    upper_too_large: i64,
    out_of_range,
    too_many_dims,
    size_too_large,
};

fn space(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r' or byte == '\x0b' or byte == '\x0c';
}

const Reader = struct {
    input: []const u8,
    at: usize = 0,

    fn peek(self: *const Reader) u8 {
        return if (self.at < self.input.len) self.input[self.at] else 0;
    }
};

/// ReadDimensionInt: strtol over an optional sign and digits.
fn dimensionInt(r: *Reader, value: *i64) ?Failure {
    const c = r.peek();
    if (!std.ascii.isDigit(c) and c != '-' and c != '+') {
        value.* = 0;
        return null;
    }
    const start = r.at;
    var at = r.at;
    var negative = false;
    if (c == '-' or c == '+') {
        negative = c == '-';
        at += 1;
    }
    const digits = at;
    var magnitude: u64 = 0;
    var overflow = false;
    while (at < r.input.len and std.ascii.isDigit(r.input[at])) : (at += 1) {
        const next = @mulWithOverflow(magnitude, 10);
        if (next[1] != 0 or next[0] > std.math.maxInt(u63)) overflow = true else magnitude = next[0] + (r.input[at] - '0');
    }
    if (at == digits) {
        // strtol reads nothing: no conversion, the pointer stays.
        r.at = start;
        value.* = 0;
        return null;
    }
    r.at = at;
    if (overflow or magnitude > 2147483648 or (!negative and magnitude > 2147483647)) return .{ .bounds = .out_of_range };
    value.* = if (negative) -@as(i64, @intCast(magnitude)) else @intCast(magnitude);
    return null;
}

/// Why `input` is not an array literal (array_in's order of checks), or
/// .none when its structure is valid. `delim` is the element type's
/// typdelim (',' and ';' for box).
pub fn check(input_raw: []const u8, delim: u8) Failure {
    // A C string ends at its first NUL.
    const input = input_raw[0 .. std.mem.indexOfScalar(u8, input_raw, 0) orelse input_raw.len];
    var r: Reader = .{ .input = input };
    var dim: [max_dims]i64 = @splat(-1);
    var ndim: usize = 0;
    // ReadArrayDimensions.
    while (true) {
        while (space(r.peek())) r.at += 1;
        if (r.peek() != '[') break;
        r.at += 1;
        if (ndim >= max_dims) return .{ .bounds = .too_many_dims };
        var lower: i64 = 0;
        var upper: i64 = 0;
        const q = r.at;
        if (dimensionInt(&r, &lower)) |failure| return failure;
        if (r.at == q) return .{ .malformed = "\"[\" must introduce explicitly-specified array dimensions." };
        if (r.peek() == ':') {
            r.at += 1;
            const q2 = r.at;
            if (dimensionInt(&r, &upper)) |failure| return failure;
            if (r.at == q2) return .{ .malformed = "Missing array dimension value." };
        } else {
            upper = lower;
            lower = 1;
        }
        if (r.peek() != ']') return .{ .malformed = "Missing \"]\" after array dimensions." };
        r.at += 1;
        if (upper < lower) return .{ .bounds = .lower_above_upper };
        if (upper == 2147483647) return .{ .bounds = .{ .upper_too_large = upper } };
        const size = upper - lower + 1;
        if (size > 2147483647) return .{ .bounds = .size_too_large };
        dim[ndim] = size;
        ndim += 1;
    }
    const specified = ndim != 0;
    if (!specified) {
        if (r.peek() != '{') return .{ .malformed = "Array value must start with \"{\" or dimension information." };
    } else {
        if (r.peek() != '=') return .{ .malformed = "Missing \"=\" after array dimensions." };
        r.at += 1;
        while (space(r.peek())) r.at += 1;
        if (r.peek() != '{') return .{ .malformed = "Array contents must start with \"{\"." };
    }
    // ReadArrayStr.
    const dimension_error: Failure = .{ .malformed = if (specified) "Specified array dimensions do not match array contents." else "Multidimensional arrays must have sub-arrays with matching dimensions." };
    var nelems: [max_dims]i64 = @splat(0);
    var nest: usize = 0;
    var frozen = specified;
    var expect_delim = false;
    while (true) {
        const token = nextToken(&r, delim);
        switch (token) {
            .failure => |failure| return failure,
            .level_start => {
                if (expect_delim) return .{ .malformed = "Unexpected \"{\" character." };
                if (nest >= max_dims) return .{ .bounds = .too_many_dims };
                nelems[nest] = 0;
                nest += 1;
                if (nest > ndim) {
                    if (frozen) return dimension_error;
                    ndim = nest;
                }
            },
            .level_end => {
                if (nelems[nest - 1] > 0 and !expect_delim) return .{ .malformed = "Unexpected \"}\" character." };
                nest -= 1;
                if (nest > 0) nelems[nest - 1] += 1;
                if (dim[nest] < 0) {
                    dim[nest] = nelems[nest];
                } else if (nelems[nest] != dim[nest]) return dimension_error;
                expect_delim = true;
            },
            .delim => {
                if (!expect_delim) return .{ .malformed = if (delim == ',') "Unexpected \",\" character." else "Unexpected \";\" character." };
                expect_delim = false;
            },
            .element => {
                if (expect_delim) return .{ .malformed = "Unexpected array element." };
                frozen = true;
                if (nest != ndim) return dimension_error;
                nelems[nest - 1] += 1;
                expect_delim = true;
            },
        }
        if (nest == 0) break;
    }
    while (r.at < input.len) : (r.at += 1) {
        if (!space(input[r.at])) return .{ .malformed = "Junk after closing right brace." };
    }
    return .none;
}

const Token = union(enum) { level_start, level_end, delim, element, failure: Failure };

const ending: Token = .{ .failure = .{ .malformed = "Unexpected end of input." } };

/// ReadArrayToken.
fn nextToken(r: *Reader, delim: u8) Token {
    while (true) {
        const c = r.peek();
        if (c == 0) return ending;
        if (c == '{') {
            r.at += 1;
            return .level_start;
        }
        if (c == '}') {
            r.at += 1;
            return .level_end;
        }
        if (c == '"') {
            r.at += 1;
            return quoted(r, delim);
        }
        if (c == delim) {
            r.at += 1;
            return .delim;
        }
        if (space(c)) {
            r.at += 1;
            continue;
        }
        return unquoted(r, delim);
    }
}

fn quoted(r: *Reader, delim: u8) Token {
    while (true) {
        const c = r.peek();
        switch (c) {
            0 => return ending,
            '\\' => {
                r.at += 1;
                if (r.peek() == 0) return ending;
                r.at += 1;
            },
            '"' => {
                r.at += 1;
                while (r.peek() != 0) : (r.at += 1) {
                    const next = r.peek();
                    if (next == delim or next == '}' or next == '{') return .element;
                    if (!space(next)) return .{ .failure = .{ .malformed = "Incorrectly quoted array element." } };
                }
                return ending;
            },
            else => r.at += 1,
        }
    }
}

fn unquoted(r: *Reader, delim: u8) Token {
    while (true) {
        const c = r.peek();
        switch (c) {
            0 => return ending,
            '{' => return .{ .failure = .{ .malformed = "Unexpected \"{\" character." } },
            '"' => return .{ .failure = .{ .malformed = "Incorrectly quoted array element." } },
            '\\' => {
                r.at += 1;
                if (r.peek() == 0) return ending;
                r.at += 1;
            },
            else => {
                if (c == delim or c == '}') return .element;
                r.at += 1;
            },
        }
    }
}

test "array_in structure" {
    try std.testing.expect(check("{1,2}", ',') == .none);
    try std.testing.expectEqualStrings("Unexpected \",\" character.", check("{foo,,bar}", ',').malformed);
    try std.testing.expectEqualStrings("Junk after closing right brace.", check("{}}", ',').malformed);
}
