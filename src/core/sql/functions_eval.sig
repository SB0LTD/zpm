//! Evaluation of the B11 builtin function families (Layer 0).
//!
//! `Builtins(config, E)` is instantiated by expr.sig's `Eval` (`E`); it
//! evaluates the bound argument list left to right (PostgreSQL evaluates
//! every argument before applying a strict function's NULL rule), then calls
//! the allocator-free kernels in functions_string.sig and friends. A planned
//! NULL call (a syntactic NULL argument, see binder.bindSignature) returns
//! NULL without executing its arguments.
const types = @import("types.sig");
const ast = @import("ast.sig");
const strings = @import("functions_string.sig");
const numeric = @import("numeric.sig");
const numeric_math = @import("numeric_math.sig");
const float_text = @import("float_text.sig");
const temporal = @import("temporal.sig");
const time_of_day = @import("time_of_day.sig");
const times = @import("functions_temporal.sig");
const formatting = @import("formatting.sig");
const datetime_decode = @import("datetime_decode.sig");
const unicode = @import("functions_unicode.sig");
const std = @import("std");
const messages = @import("messages.sig");
const Error = types.Error;
const none = ast.none;

pub fn Builtins(comptime config: types.Config, comptime E: type) type {
    const V = types.Values(config);
    const Io = @import("value.sig").Io(config);
    return struct {
        const max_args = 7;

        /// A string function's own refusal (varlena.c / oracle_compat.c).
        noinline fn stringFailure(ctx: *const E.Context, err: Error, comptime fmt: []const u8, args: anytype) Error {
            if (ctx.session.report) |report| _ = report.begin(err).message(fmt, args);
            return err;
        }

        /// report_invalid_encoding_db over a character cut short: its
        /// bytes left, at most 8 (22021).
        noinline fn invalidText(ctx: *const E.Context, err: Error, text: []const u8) Error {
            if (err != error.CharacterNotInRepertoire) return err;
            const at = strings.truncatedChar(text) orelse return stringFailure(ctx, err, "invalid byte sequence for encoding \"UTF8\"", .{});
            var list: [8 * 5]u8 = undefined;
            const bytes = text[at..][0..@min(text.len - at, 8)];
            return stringFailure(ctx, err, "invalid byte sequence for encoding \"UTF8\": {s}", .{@import("encoding.sig").byteList(bytes, &list)});
        }

        /// A date_bin stride in microseconds, null when it overflows.
        fn binWidth(stride: *const temporal.Interval) ?i64 {
            const days = @mulWithOverflow(@as(i64, stride.days), temporal.usecs_per_day);
            const width = @addWithOverflow(days[0], stride.us);
            return if (days[1] != 0 or width[1] != 0) null else width[0];
        }

        /// timestamp_bin / timestamptz_bin's messages.
        noinline fn dateBinFailure(ctx: *const E.Context, err: Error, stride: *const temporal.Interval, input: i64, origin: i64) Error {
            return switch (err) {
                error.UnsupportedStatement => stringFailure(ctx, err, "timestamps cannot be binned into intervals containing months or years", .{}),
                error.DatetimeFieldOverflow => if (!temporal.finiteTimestamp(origin))
                    stringFailure(ctx, err, "origin out of range", .{})
                else if (!temporal.finiteInterval(stride.*))
                    stringFailure(ctx, err, "timestamps cannot be binned into infinite intervals", .{})
                else if (binWidth(stride) == null)
                    stringFailure(ctx, err, "interval out of range", .{})
                else if (binWidth(stride).? <= 0)
                    stringFailure(ctx, err, "stride must be greater than zero", .{})
                else if (@subWithOverflow(input, origin)[1] != 0)
                    stringFailure(ctx, err, "interval out of range", .{})
                else
                    stringFailure(ctx, err, "timestamp out of range", .{}),
                else => err,
            };
        }

        fn node(ctx: *const E.Context, id: u16) *const ast.Node {


            return &ctx.pool.nodes[id];
        }

        /// Evaluates every argument; true when one is NULL (strict result).
        fn arguments(ctx: *const E.Context, n: *const ast.Node, cells: *[max_args]V.Cell) Error!bool {
            var any_null = false;
            var item = n.b;
            var index: usize = 0;
            while (item != none) : (item = node(ctx, item).next) {
                if (index == max_args) return error.UndefinedFunction;
                cells[index] = try E.eval(ctx, item);
                if (cells[index] == .null_value) any_null = true;
                index += 1;
            }
            return any_null;
        }

        /// The bytes of a bound text argument (CHAR(n) keeps its padding).
        fn textOf(cell: *const V.Cell) []const u8 {
            return switch (cell.*) {
                .bpchar => |*value| value.slice(),
                else => cell.text.slice(),
            };
        }

        fn int32Of(cell: *const V.Cell) i32 {
            return @intCast(cell.integer);
        }

        fn textCell(bytes: []const u8) Error!V.Cell {
            if (bytes.len > config.text_bytes) return error.TextCapacity;
            var text: V.Text = .{ .len = bytes.len };
            @memcpy(text.bytes[0..bytes.len], bytes);
            return .{ .text = text };
        }

        /// A text result of `bytes`: out of line in the statement value
        /// region when longer than a cell (value-heap lane).
        fn textValue(ctx: *const E.Context, bytes: []const u8) Error!V.Cell {
            if (bytes.len <= config.text_bytes) return textCell(bytes);
            return .{ .text = try Io.textIn(bytes, ctx.session) };
        }

        /// The functions that write their text into `out`; a result that
        /// outgrows a cell is written again into the statement value region
        /// (produceOutOfLine; the arguments are not evaluated again).
        fn produce(ctx: *const E.Context, n: *const ast.Node, cells: *const [max_args]V.Cell, count: usize, out: *strings.Out) Error!void {
            const control = ctx.session.control;
            const ascii = n.input_ctype == .c;
            switch (n.func) {
                .quote_ident, .quote_literal => try strings.quoteSql(textOf(&cells[0]), n.func == .quote_ident, ctx.session.quote_all_identifiers, out, control),
                .lower, .casefold, .upper, .initcap => if (n.input_ctype == .builtin_utf8 or n.input_ctype == .unicode_fast)
                    try strings.mapCaseUnicode(textOf(&cells[0]), if (n.func == .upper) .upper else if (n.func == .initcap) .initcap else .lower, n.func == .casefold, n.input_ctype == .unicode_fast, out, control)

                else
                    try strings.mapCaseCtype(textOf(&cells[0]), if (n.func == .upper) .upper else if (n.func == .initcap) .initcap else .lower, ascii, out, control),

                .replace => try strings.replace(textOf(&cells[0]), textOf(&cells[1]), textOf(&cells[2]), out, control),
                .translate => try strings.translate(textOf(&cells[0]), textOf(&cells[1]), textOf(&cells[2]), out, control),
                .repeat => try strings.repeat(textOf(&cells[0]), int32Of(&cells[1]), out, control),
                .reverse => try strings.reverse(textOf(&cells[0]), out, control),
                .lpad, .rpad => try strings.pad(textOf(&cells[0]), int32Of(&cells[1]), if (count == 3) textOf(&cells[2]) else " ", n.func == .lpad, out, control),
                .overlay => {
                    const placing = textOf(&cells[1]);
                    const length: i32 = if (count == 4) int32Of(&cells[3]) else @intCast(try strings.charLength(placing, control));
                    try strings.overlay(textOf(&cells[0]), placing, int32Of(&cells[2]), length, out, control);
                },
                else => return error.UnsupportedStatement,
            }
        }

        noinline fn produceOutOfLine(ctx: *const E.Context, n: *const ast.Node, cells: *const [max_args]V.Cell, count: usize) Error!V.Cell {
            if (comptime config.text_bytes < @sizeOf(usize)) return error.TextCapacity;
            const region = Io.spillRegion(ctx.session) orelse return error.TextCapacity;
            var out: strings.Out = .{ .bytes = region.available() };
            produce(ctx, n, cells, count, &out) catch |err| return if (err == error.TextCapacity) error.WorkspaceCapacity else err;
            if (out.len > Io.outOfLineLimit(ctx.session)) return error.ProgramLimitExceeded;
            if (out.len <= config.text_bytes) return textCell(out.bytes[0..out.len]);
            region.used += out.len;
            return .{ .text = V.Text.fromValueBytes(out.bytes[0..out.len]) };
        }

        pub fn call(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            if (n.planned_null) return .null_value;
            const control = ctx.session.control;
            switch (n.func) {
                .concat, .concat_ws => return concat(ctx, n),
                .overlaps, .overlaps_tz => return overlaps(ctx, n),
                else => {},
            }
            var cells: [max_args]V.Cell = undefined;
            if (try arguments(ctx, n, &cells)) return .null_value;
            var result: V.Text = .{};
            var out: strings.Out = .{ .bytes = &result.bytes };
            const count = argumentCount(ctx, n);
            // Functions that need a collation (B11 wave 6): conflicting
            // implicit collations are 42P22 when they run.
            switch (n.func) {
                .lower, .upper, .initcap, .casefold, .strpos, .starts_with, .replace, .split_part => if (n.input_ctype == .indeterminate) return error.IndeterminateCollation,
                else => {},
            }
            switch (n.func) {
                .quote_ident, .quote_literal, .lower, .casefold, .upper, .initcap, .replace, .translate, .repeat, .reverse, .lpad, .rpad, .overlay => produce(ctx, n, &cells, count, &out) catch |err| {
                    if (err == error.CharacterNotInRepertoire and n.func == .reverse) return invalidText(ctx, err, textOf(&cells[0]));
                    if (err != error.TextCapacity or Io.spillRegion(ctx.session) == null) return err;
                    return produceOutOfLine(ctx, n, &cells, count);
                },
                .char_length => return .{ .integer = @intCast(strings.textLength(textOf(&cells[0]), control) catch |err| return invalidText(ctx, err, textOf(&cells[0]))) },
                .octet_length => return .{ .integer = @intCast(textOf(&cells[0]).len) },
                .bit_length => return .{ .integer = @as(i64, @intCast(textOf(&cells[0]).len)) * 8 },
                .ascii => return .{ .integer = strings.ascii(textOf(&cells[0])) catch |err| return stringFailure(ctx, err, "invalid byte sequence for encoding \"UTF8\"", .{}) },
                .substring => return textValue(ctx, strings.substring(textOf(&cells[0]), cells[1].integer, if (count == 3) cells[2].integer else null, control) catch |err| return invalidText(ctx, err, textOf(&cells[0]))),
                .btrim, .ltrim, .rtrim => {
                    const set = if (count == 2) textOf(&cells[1]) else " ";
                    return textValue(ctx, try strings.trim(textOf(&cells[0]), set, n.func != .rtrim, n.func != .ltrim, control));
                },
                .strpos => return .{ .integer = try strings.position(textOf(&cells[0]), textOf(&cells[1]), control) },
                .starts_with => return .{ .boolean = strings.startsWith(textOf(&cells[0]), textOf(&cells[1])) },
                .left => return textValue(ctx, try strings.left(textOf(&cells[0]), int32Of(&cells[1]), control)),
                .right => return textValue(ctx, try strings.right(textOf(&cells[0]), int32Of(&cells[1]), control)),
                .split_part => {
                    if (int32Of(&cells[2]) == 0) return stringFailure(ctx, error.InvalidParameterValue, "field position must not be zero", .{});
                    return textValue(ctx, try strings.splitPart(textOf(&cells[0]), textOf(&cells[1]), int32Of(&cells[2]), control));
                },
                .chr => {
                    // chr(): PostgreSQL's refusals, in its order.
                    const code = cells[0].integer;
                    if (code < 0) return stringFailure(ctx, error.InvalidParameterValue, "character number must be positive", .{});
                    if (code == 0) return stringFailure(ctx, error.ProgramLimitExceeded, "null character not permitted", .{});
                    if (code > 0x10ffff) return stringFailure(ctx, error.ProgramLimitExceeded, "requested character too large for encoding: {d}", .{code});
                    if (code >= 0xd800 and code <= 0xdfff) return stringFailure(ctx, error.ProgramLimitExceeded, "requested character not valid for encoding: {d}", .{code});
                    try strings.chr(code, &out);
                },

                .to_hex => try strings.toHex(cells[0].integer, if (node(ctx, n.b).ty == .int8) 64 else 32, &out),
                .power, .ln, .log, .log10, .exp, .mod, .div, .pi, .degrees, .radians, .cbrt, .sin, .cos, .sind, .cosd, .tan, .cot, .asin, .acos, .atan, .atan2,
                .gcd, .lcm, .scale, .min_scale, .trim_scale => return mathematical(n, &cells, count, control, Io.spillRegion(ctx.session)) catch |err| return mathFailure(ctx, n, &cells, count, err),
                .width_bucket, .sinh, .cosh, .tanh, .asinh, .acosh, .atanh, .tand, .cotd, .asind, .acosd, .atand, .atan2d, .factorial => return mathematical(n, &cells, count, control, Io.spillRegion(ctx.session)) catch |err| return mathFailure(ctx, n, &cells, count, err),
                .extract, .extract_tz, .date_part, .date_part_tz, .date_trunc, .date_trunc_tz, .date_bin, .age, .age_tz, .justify_days, .justify_hours,
                .justify_interval, .make_date, .make_time, .make_timestamp, .make_timestamptz, .date_add, .date_subtract, .isfinite => return temporalValue(ctx, n, &cells, count),
                .to_date, .to_number, .to_timestamp => return formatValue(ctx, n, &cells, count),
                .normalize, .is_normalized => {
                    const form = if (count == 2) unicode.formOf(textOf(&cells[1])) orelse
                        return stringFailure(ctx, error.InvalidParameterValue, "invalid normalization form: {s}", .{textOf(&cells[1])}) else .nfc;
                    const input = textOf(&cells[0]);
                    if (n.func == .normalize) {
                        result.len = try unicode.normalize(input, form, &result.bytes, control);
                        return .{ .text = result };
                    }
                    // A form longer than the buffer cannot equal the input.
                    const length = unicode.normalize(input, form, &result.bytes, control) catch |err| {
                        if (err == error.TextCapacity) return .{ .boolean = false };
                        return err;
                    };
                    return .{ .boolean = length == input.len and types.same(result.bytes[0..length], input) };
                },
                else => unreachable,
            }
            result.len = out.len;
            return .{ .text = result };
        }

        const M = numeric_math.Math(config.numeric_digits);
        const NOps = numeric.Ops(config.numeric_digits);

        fn node_numeric(cells: *const [max_args]V.Cell) bool {
            return cells[0] == .numeric;
        }

        /// check_float8_val: an infinite result from finite input overflows,
        /// a zero result from non-zero input underflows (22003).
        fn checked(result: f64, input_infinite: bool, may_be_zero: bool) Error!V.Cell {
            if (float_text.isInf(result) and !input_infinite) return error.NumericValueOutOfRange;
            if (result == 0 and !may_be_zero) return error.NumericValueOutOfRange;
            return .{ .float8 = result };
        }

        fn nan() f64 {
            return float_text.nan(f64);
        }

        /// dpow.
        fn powFloat(x: f64, y: f64) Error!V.Cell {
            if (x != x) return .{ .float8 = if (y != y or y != 0) nan() else 1 };
            if (y != y) return .{ .float8 = if (x != 1) nan() else 1 };
            if (x == 0 and y < 0) return error.InvalidArgumentForPowerFunction;
            if (x < 0 and @floor(y) != y) return error.InvalidArgumentForPowerFunction;
            if (float_text.isInf(y)) {
                const magnitude = @abs(x);
                if (magnitude == 1) return .{ .float8 = 1 };
                if (y > 0) return .{ .float8 = if (magnitude > 1) y else 0 };
                return .{ .float8 = if (magnitude > 1) 0 else -y };
            }
            if (float_text.isInf(x)) {
                if (y == 0) return .{ .float8 = 1 };
                if (x > 0) return .{ .float8 = if (y > 0) x else 0 };
                const half = y / 2;
                const odd = @floor(half) != half;
                if (y > 0) return .{ .float8 = if (odd) x else -x };
                return .{ .float8 = if (odd) -0.0 else 0.0 };
            }
            const odd = @abs(y) < 9007199254740992 and @rem(y, 2) != 0;
            if (x == 0) {
                if (y == 0) return .{ .float8 = 1 };
                const negative_zero = odd and @as(u64, @bitCast(x)) >> 63 != 0;
                return .{ .float8 = if (negative_zero) -0.0 else 0.0 };
            }
            return .{ .float8 = try numeric_math.Doubles.pow(x, y, x < 0 and odd) };
        }

        fn logFloat(x: f64, base10: bool) Error!V.Cell {
            if (x == 0) return error.InvalidArgumentForLogarithm;
            if (x < 0) return error.InvalidArgumentForLogarithm;
            if (x != x or float_text.isInf(x)) return .{ .float8 = x };
            return .{ .float8 = if (base10) try numeric_math.Doubles.log10(x) else try numeric_math.Doubles.ln(x) };
        }

        /// dsin/dcos/dtan/dcot: NaN passes through, infinities are 22003.
        fn trigonometric(func: ast.Func, x: f64) Error!V.Cell {
            if (x != x) return .{ .float8 = nan() };
            if (float_text.isInf(x)) return error.NumericValueOutOfRange;
            const result = switch (func) {
                .sin => @sin(x),
                .cos => @cos(x),
                .tan => @tan(x),
                .cot => 1.0 / @tan(x),
                else => unreachable,
            };
            if (func != .cot and func != .tan and float_text.isInf(result)) return error.NumericValueOutOfRange;
            return .{ .float8 = result };
        }

        fn integerGcd(a: i64, b: i64, ty: ast.Type, control: strings.Control) Error!i128 {
            var x: i128 = if (a < 0) -@as(i128, a) else a;
            var y: i128 = if (b < 0) -@as(i128, b) else b;
            while (y != 0) {
                if (control) |active| try active.checkpoint();
                const t = @rem(x, y);
                x = y;
                y = t;
            }
            const high: i128 = if (ty == .int8) 9223372036854775807 else 2147483647;
            if (x > high) return error.IntegerOverflow;
            return x;
        }

        /// The sign of a numeric or float argument (0 for zero or another
        /// kind of value).
        fn argumentSign(cell: *const V.Cell) i8 {
            return switch (cell.*) {
                .numeric => |*value| if (value.special == .ninf or (value.special == .finite and value.negative and !value.isZero())) -1 else if (value.special == .finite and value.isZero()) 0 else 1,
                .float8 => |value| if (value < 0) -1 else if (value == 0) 0 else 1,
                .integer => |value| if (value < 0) -1 else if (value == 0) 0 else 1,
                else => 1,
            };
        }

        /// dlog1 / dpow / numeric_ln ... messages (messages lane).
        noinline fn mathFailure(ctx: *const E.Context, n: *const ast.Node, cells: *const [max_args]V.Cell, count: usize, err: Error) Error {
            const report = ctx.session.report orelse return err;
            switch (err) {
                error.InvalidArgumentForLogarithm => {
                    var zero = false;
                    for (cells[0..count]) |*cell| zero = zero or argumentSign(cell) == 0;
                    _ = report.begin(err).message("cannot take logarithm of {s}", .{if (zero) "zero" else "a negative number"});
                    // log(numeric) and log10(numeric) are the SQL function
                    // `select pg_catalog.log(10, $1)` (pg_proc.dat).
                    if ((n.func == .log or n.func == .log10) and count == 1 and cells[0] == .numeric)
                        report.appendPrint(.context, "SQL function \"{s}\" statement 1", .{if (n.func == .log) "log" else "log10"});
                },
                error.InvalidArgumentForPowerFunction => if (n.func == .power and count == 2) {
                    if (argumentSign(&cells[0]) == 0) {
                        _ = report.begin(err).message("zero raised to a negative power is undefined", .{});
                    } else _ = report.begin(err).message("a negative number raised to a non-integer power yields a complex result", .{});
                },
                error.IntegerOverflow, error.NumericValueOutOfRange => switch (n.ty) {
                    .int2 => _ = report.begin(err).message("smallint out of range", .{}),
                    .int4 => _ = report.begin(err).message("integer out of range", .{}),
                    .int8 => _ = report.begin(err).message("bigint out of range", .{}),
                    // numeric_fac's refusal; make_result's overflow.
                    .numeric => if (n.func == .factorial and count == 1 and argumentSign(&cells[0]) < 0) {
                        _ = report.begin(err).message("factorial of a negative number is undefined", .{});
                    } else {
                        _ = report.begin(err).message("value overflows numeric format", .{});
                    },
                    // float_overflow_error / float_underflow_error.
                    .float8, .float4 => if (switch (n.func) {
                        .sin, .cos, .tan, .cot, .asin, .acos, .sind, .cosd, .tand, .cotd, .asind, .acosd, .acosh, .atanh => true,
                        else => false,
                    }) {
                        _ = report.begin(err).message("input is out of range", .{});
                    } else {
                        const underflow = switch (n.func) {
                            .power => count == 2 and cells[0] == .float8 and cells[1] == .float8 and cells[1].float8 * @log(@abs(cells[0].float8)) < 0,
                            .exp => count == 1 and cells[0] == .float8 and cells[0].float8 < 0,
                            else => false,
                        };
                        _ = report.begin(err).message("value out of range: {s}", .{if (underflow) "underflow" else "overflow"});
                    },
                    else => {},
                },
                // width_bucket's argument checks, in their order.
                error.InvalidArgumentForWidthBucket => if (n.func == .width_bucket and count == 4) {
                    const numeric_args = cells[0] == .numeric;
                    const not_number = if (numeric_args) cells[0].numeric.special == .nan or cells[1].numeric.special == .nan or cells[2].numeric.special == .nan else cells[0].float8 != cells[0].float8 or cells[1].float8 != cells[1].float8 or cells[2].float8 != cells[2].float8;
                    const infinite = if (numeric_args) cells[1].numeric.special != .finite or cells[2].numeric.special != .finite else float_text.isInf(cells[1].float8) or float_text.isInf(cells[2].float8);
                    _ = report.begin(err).message("{s}", .{if (cells[3].integer <= 0) "count must be greater than zero" else if (not_number) "operand, lower bound, and upper bound cannot be NaN" else if (infinite) "lower and upper bounds must be finite" else "lower bound cannot equal upper bound"});
                },
                else => {},
            }
            return err;
        }

        fn mathematical(n: *const ast.Node, cells: *const [max_args]V.Cell, count: usize, control: strings.Control, region: numeric.Region) Error!V.Cell {
            // One-argument numeric overloads; log(x) is log(10, x).
            const unary_numeric = count == 1 and node_numeric(cells);
            if (unary_numeric) {
                const value = &cells[0].numeric;
                switch (n.func) {
                    .ln => return .{ .numeric = try M.lnIn(value, control, region) },
                    .log, .log10 => {
                        const base = M.make(10, 0) catch return error.NumericCapacity;
                        return .{ .numeric = try M.logIn(&base, value, control, region) };
                    },
                    .exp => return .{ .numeric = try M.expIn(value, control, region) },
                    .scale => return if (value.special != .finite) .null_value else .{ .integer = value.dscale },
                    .min_scale => return if (M.minScale(value)) |scale| .{ .integer = scale } else .null_value,
                    .trim_scale => return .{ .numeric = try M.trimScaleIn(value, region) },
                    else => {},
                }
            }
            switch (n.func) {
                .power => return if (n.ty == .numeric) .{ .numeric = try M.powerIn(&cells[0].numeric, &cells[1].numeric, control, region) } else powFloat(cells[0].float8, cells[1].float8),
                .log => if (count == 2) return .{ .numeric = try M.logIn(&cells[0].numeric, &cells[1].numeric, control, region) },
                .div => return .{ .numeric = try M.divTruncIn(&cells[0].numeric, &cells[1].numeric, region) },
                .mod => {
                    if (n.ty == .numeric) return .{ .numeric = try NOps.modIn(&cells[0].numeric, &cells[1].numeric, region) };
                    const a = cells[0].integer;
                    const b = cells[1].integer;
                    if (b == 0) return error.DivisionByZero;
                    return .{ .integer = if (b == -1) 0 else @rem(a, b) };
                },
                .gcd, .lcm => {
                    if (n.ty == .numeric) return .{ .numeric = try M.gcdLcmIn(&cells[0].numeric, &cells[1].numeric, n.func == .lcm, control, region) };
                    const a = cells[0].integer;
                    const b = cells[1].integer;
                    // int4lcm / int8lcm: a zero argument is 0 before the gcd.
                    if (n.func == .lcm and (a == 0 or b == 0)) return .{ .integer = 0 };
                    const divisor = try integerGcd(a, b, n.ty, control);
                    if (n.func == .gcd) return .{ .integer = @intCast(divisor) };
                    const product = @divTrunc(@as(i128, a), divisor) * @as(i128, b);
                    const magnitude = if (product < 0) -product else product;
                    const high: i128 = if (n.ty == .int8) 9223372036854775807 else 2147483647;
                    if (magnitude > high) return error.IntegerOverflow;
                    return .{ .integer = @intCast(magnitude) };
                },
                .pi => return .{ .float8 = 3.14159265358979323846 },
                .width_bucket => return if (cells[0] == .numeric) widthBucketNumeric(cells, control, region) else widthBucketFloat(cells),
                .factorial => {
                    // numeric_fac: negative is 22003 (PostgreSQL 18); 0! = 1! = 1.
                    const value = cells[0].integer;
                    if (value < 0) return error.NumericValueOutOfRange;
                    // numeric_fac fails at once when the result would
                    // overflow the numeric format (32177! is the last that
                    // fits): 22003 "value overflows numeric format".
                    if (value > 32177) return error.NumericValueOutOfRange;
                    var product = NOps.fromInt(1);
                    var factor: i64 = 2;
                    while (factor <= value) : (factor += 1) {
                        if (control) |active| try active.checkpoint();
                        product = try NOps.mulIn(&product, &NOps.fromInt(factor), region);
                    }
                    return .{ .numeric = product };
                },
                else => {},
            }
            const x = cells[0].float8;
            switch (n.func) {
                .ln => return logFloat(x, false),
                .log, .log10 => return logFloat(x, true),
                .exp => {
                    if (x != x) return .{ .float8 = x };
                    if (float_text.isInf(x)) return .{ .float8 = if (x > 0) x else 0 };
                    return .{ .float8 = try numeric_math.Doubles.exp(x) };
                },
                .cbrt => return checked(cbrt(x), float_text.isInf(x), x == 0),
                .degrees => return checked(x / radians_per_degree, float_text.isInf(x), x == 0),
                .radians => return checked(x * radians_per_degree, float_text.isInf(x), x == 0),
                .sin, .cos, .tan, .cot => return trigonometric(n.func, x),
                .sind, .cosd => return degreeTrig(n.func, x),
                .asin, .acos => {
                    if (x != x) return .{ .float8 = x };
                    if (x < -1 or x > 1) return error.NumericValueOutOfRange;
                    return .{ .float8 = if (n.func == .asin) std.math.asin(x) else std.math.acos(x) };
                },
                .atan => return .{ .float8 = if (x != x) x else std.math.atan(x) },
                .atan2 => {
                    const y = cells[1].float8;
                    if (x != x or y != y) return .{ .float8 = nan() };
                    return .{ .float8 = std.math.atan2(x, y) };
                },
                .sinh, .cosh, .tanh, .asinh, .acosh, .atanh => return hyperbolic(n.func, x),
                .tand, .cotd => return tangentDegrees(n.func == .cotd, x),
                .asind, .acosd => {
                    if (x != x) return .{ .float8 = x };
                    if (x < -1 or x > 1) return error.NumericValueOutOfRange;
                    if (n.func == .asind) return .{ .float8 = if (x >= 0) asindQ1(x) else -asindQ1(-x) };
                    return .{ .float8 = if (x >= 0) acosdQ1(x) else 90.0 + asindQ1(-x) };
                },
                .atand => return .{ .float8 = if (x != x) x else (std.math.atan(x) / std.math.atan(runtimeOne())) * 45.0 },
                .atan2d => {
                    const y = cells[1].float8;
                    if (x != x or y != y) return .{ .float8 = nan() };
                    return .{ .float8 = (std.math.atan2(x, y) / std.math.atan(runtimeOne())) * 45.0 };
                },
                else => unreachable,
            }
        }

        /// width_bucket_float8.
        fn widthBucketFloat(cells: *const [max_args]V.Cell) Error!V.Cell {
            const operand = cells[0].float8;
            const low = cells[1].float8;
            const high = cells[2].float8;
            const count = cells[3].integer;
            if (count <= 0) return error.InvalidArgumentForWidthBucket;
            if (operand != operand or low != low or high != high) return error.InvalidArgumentForWidthBucket;
            if (float_text.isInf(low) or float_text.isInf(high)) return error.InvalidArgumentForWidthBucket;
            if (low == high) return error.InvalidArgumentForWidthBucket;
            const below = if (low < high) operand < low else operand > low;
            const above = if (low < high) operand >= high else operand <= high;
            if (below) return .{ .integer = 0 };
            if (above) {
                if (count == 2147483647) return error.IntegerOverflow;
                return .{ .integer = count + 1 };
            }
            const span = if (low < high) high - low else low - high;
            const offset = if (low < high) operand - low else low - operand;
            const total: f64 = @floatFromInt(count);
            const scaled = if (!float_text.isInf(span)) total * (offset / span) else total * ((if (low < high) operand / 2 - low / 2 else low / 2 - operand / 2) / (if (low < high) high / 2 - low / 2 else low / 2 - high / 2));
            var result: i64 = @intFromFloat(@trunc(scaled));
            // The quotient can round up to 1.0.
            if (result >= count) result = count - 1;
            return .{ .integer = result + 1 };
        }

        /// width_bucket_numeric: floor((x - low) * count / (high - low)) + 1,
        /// computed exactly.
        fn widthBucketNumeric(cells: *const [max_args]V.Cell, control: strings.Control, region: numeric.Region) Error!V.Cell {
            _ = control;
            const operand = &cells[0].numeric;
            const low = &cells[1].numeric;
            const high = &cells[2].numeric;
            const count = cells[3].integer;
            if (count <= 0) return error.InvalidArgumentForWidthBucket;
            if (operand.special == .nan or low.special == .nan or high.special == .nan) return error.InvalidArgumentForWidthBucket;
            if (low.special != .finite or high.special != .finite) return error.InvalidArgumentForWidthBucket;
            const order = numeric.compareValues(low, high);
            if (order == 0) return error.InvalidArgumentForWidthBucket;
            const versus_low = numeric.compareValues(operand, low);
            const versus_high = numeric.compareValues(operand, high);
            if ((order < 0 and versus_low < 0) or (order > 0 and versus_low > 0)) return .{ .integer = 0 };
            if ((order < 0 and versus_high >= 0) or (order > 0 and versus_high <= 0)) {
                if (count == 2147483647) return error.IntegerOverflow;
                return .{ .integer = count + 1 };
            }
            const offset = if (order < 0) try NOps.subIn(operand, low, region) else try NOps.subIn(low, operand, region);
            const span = if (order < 0) try NOps.subIn(high, low, region) else try NOps.subIn(low, high, region);
            const scaled = try NOps.mulIn(&offset, &NOps.fromInt(count), region);
            const bucket = try M.divTruncIn(&scaled, &span, region);
            const whole = NOps.toInt(&bucket, -2147483648, 2147483647) catch return error.IntegerOverflow;
            return .{ .integer = whole + 1 };
        }

        /// glibc's cbrt (sysdeps/ieee754/dbl-64/s_cbrt.c), which PostgreSQL
        /// calls: a polynomial seed, one Halley step and a 2^(k/3) factor.
        /// It is not correctly rounded (cbrt(27) = 3.0000000000000004).
        fn cbrt(x: f64) f64 {
            if (x != x or float_text.isInf(x) or x == 0) return x + x;
            const parts = std.math.frexp(@abs(x));
            const xm = parts.significand;
            const xe: i32 = parts.exponent;
            const u = (0.354895765043919860 + ((1.50819193781584896 + ((-2.11499494167371287 + ((2.44693122563534430 +
                ((-1.83469277483613086 + (0.784932344976639262 - 0.145263899385486377 * xm) * xm) * xm)) * xm)) * xm)) * xm));
            const t2 = u * u * u;
            // Double divisions, as C folds them (not comptime_float).
            const cbrt2: f64 = 1.2599210498948731648;
            const sqr_cbrt2: f64 = 1.5874010519681994748;
            const factor = [5]f64{ 1.0 / sqr_cbrt2, 1.0 / cbrt2, 1.0, cbrt2, sqr_cbrt2 };
            const ym = u * (t2 + 2.0 * xm) / (2.0 * t2 + xm) * factor[@intCast(2 + @rem(xe, 3))];
            const result = std.math.ldexp(ym, @divTrunc(xe, 3));
            return if (x < 0) -result else result;
        }

        /// dsinh, dcosh, dtanh, dasinh, dacosh, datanh: the C library's
        /// formulas (fdlibm, as glibc computes them) over correctly rounded
        /// exp and log, expm1 and log1p, as PostgreSQL's results are.
        fn hyperbolic(func: ast.Func, x: f64) Error!V.Cell {
            if (x != x) return .{ .float8 = x };
            const a = @abs(x);
            const negative = float_text.signbit(x);
            switch (func) {
                .sinh => {
                    if (float_text.isInf(x)) return .{ .float8 = x };
                    const h: f64 = if (negative) -0.5 else 0.5;
                    if (a < 22) {
                        if (a < 0x1.0p-28) return .{ .float8 = x };
                        const t = std.math.expm1(a);
                        if (a < 1) return .{ .float8 = h * (2.0 * t - t * t / (t + 1.0)) };
                        return .{ .float8 = h * (t + t / (t + 1.0)) };
                    }
                    if (a < 709.782712893384) return .{ .float8 = h * try numeric_math.Doubles.exp(a) };
                    if (a <= 710.4758600739439) {
                        const w = try numeric_math.Doubles.exp(0.5 * a);
                        return .{ .float8 = (h * w) * w };
                    }
                    return .{ .float8 = if (negative) -float_text.inf(f64) else float_text.inf(f64) };
                },
                .cosh => {
                    if (float_text.isInf(x)) return .{ .float8 = a };
                    if (a < 22) {
                        if (a < 0.34657359027997264) {
                            if (a < 0x1.0p-55) return .{ .float8 = 1.0 };
                            const t = std.math.expm1(a);
                            const w = 1.0 + t;
                            return .{ .float8 = 1.0 + (t * t) / (w + w) };
                        }
                        const t = try numeric_math.Doubles.exp(a);
                        return .{ .float8 = 0.5 * t + 0.5 / t };
                    }
                    if (a < 709.782712893384) return .{ .float8 = 0.5 * try numeric_math.Doubles.exp(a) };
                    if (a <= 710.4758600739439) {
                        const w = try numeric_math.Doubles.exp(0.5 * a);
                        return .{ .float8 = (0.5 * w) * w };
                    }
                    return .{ .float8 = float_text.inf(f64) };
                },
                .tanh => {
                    if (float_text.isInf(x)) return .{ .float8 = if (negative) -1.0 else 1.0 };
                    var z: f64 = 1.0;
                    if (a < 22) {
                        if (a == 0) return .{ .float8 = x };
                        if (a < 0x1.0p-55) return .{ .float8 = x * (1.0 + x) };
                        if (a >= 1) {
                            const t = std.math.expm1(2.0 * a);
                            z = 1.0 - 2.0 / (t + 2.0);
                        } else {
                            const t = std.math.expm1(-2.0 * a);
                            z = -t / (t + 2.0);
                        }
                    }
                    return .{ .float8 = if (negative) -z else z };
                },
                .asinh => {
                    if (float_text.isInf(x) or a < 0x1.0p-28) return .{ .float8 = x };
                    const w = if (a > 0x1.0p28)
                        try numeric_math.Doubles.ln(a) + 6.93147180559945286227e-01
                    else if (a > 2.0)
                        try numeric_math.Doubles.ln(2.0 * a + 1.0 / (@sqrt(a * a + 1.0) + a))
                    else
                        std.math.log1p(a + (a * a) / (1.0 + @sqrt(1.0 + a * a)));
                    return .{ .float8 = if (negative) -w else w };
                },
                .acosh => {
                    if (x < 1) return error.NumericValueOutOfRange;
                    if (float_text.isInf(x)) return .{ .float8 = x };
                    if (x >= 0x1.0p28) return .{ .float8 = try numeric_math.Doubles.ln(x) + 6.93147180559945286227e-01 };
                    if (x == 1) return .{ .float8 = 0 };
                    if (x > 2.0) return .{ .float8 = try numeric_math.Doubles.ln(2.0 * x - 1.0 / (x + @sqrt(x * x - 1.0))) };
                    const t = x - 1.0;
                    return .{ .float8 = std.math.log1p(t + @sqrt(2.0 * t + t * t)) };
                },
                .atanh => {
                    if (x < -1 or x > 1) return error.NumericValueOutOfRange;
                    if (x == -1) return .{ .float8 = -float_text.inf(f64) };
                    if (x == 1) return .{ .float8 = float_text.inf(f64) };
                    var t: f64 = undefined;
                    if (a < 0.5) {
                        if (a < 0x1.0p-28) return .{ .float8 = x };
                        t = a + a;
                        t = 0.5 * std.math.log1p(t + t * a / (1.0 - a));
                    } else t = 0.5 * std.math.log1p((a + a) / (1.0 - a));
                    return .{ .float8 = if (negative) -t else t };
                },
                else => unreachable,
            }
        }

        /// 1.0 the optimizer cannot fold (float.c computes its degree
        /// constants at run time for the same reason).
        fn runtimeOne() f64 {
            const one: *volatile const f64 = &runtime_one;
            return one.*;
        }
        var runtime_one: f64 = 1.0;

        fn sind0To30(x: f64) f64 {
            const sin_30 = @sin(30.0 * runtimeOne() * radians_per_degree);
            return (@sin(x * radians_per_degree) / sin_30) / 2.0;
        }

        fn cosd0To60(x: f64) f64 {
            const one_minus_cos_60 = 1.0 - @cos(60.0 * runtimeOne() * radians_per_degree);
            return 1.0 - ((1.0 - @cos(x * radians_per_degree)) / one_minus_cos_60) / 2.0;
        }

        fn sindQ1(x: f64) f64 {
            return if (x <= 30.0) sind0To30(x) else cosd0To60(90.0 - x);
        }

        fn cosdQ1(x: f64) f64 {
            return if (x <= 60.0) cosd0To60(x) else sind0To30(90.0 - x);
        }

        fn asindQ1(x: f64) f64 {
            const asin_0_5 = std.math.asin(0.5 * runtimeOne());
            const acos_0_5 = std.math.acos(0.5 * runtimeOne());
            if (x <= 0.5) return (std.math.asin(x) / asin_0_5) * 30.0;
            return 90.0 - (std.math.acos(x) / acos_0_5) * 60.0;
        }

        fn acosdQ1(x: f64) f64 {
            const asin_0_5 = std.math.asin(0.5 * runtimeOne());
            const acos_0_5 = std.math.acos(0.5 * runtimeOne());
            if (x <= 0.5) return 90.0 - (std.math.asin(x) / asin_0_5) * 30.0;
            return (std.math.acos(x) / acos_0_5) * 60.0;
        }

        /// dtand / dcotd: reduce to [0, 90] degrees, then sind_q1 / cosd_q1
        /// scaled so 45 degrees is exactly 1; zero is never negative.
        fn tangentDegrees(cotangent: bool, input: f64) Error!V.Cell {
            if (input != input) return .{ .float8 = input };
            if (float_text.isInf(input)) return error.NumericValueOutOfRange;
            var x = @rem(input, 360.0);
            var sign: f64 = 1.0;
            if (x < 0) {
                x = -x;
                sign = -sign;
            }
            if (x > 180.0) {
                x = 360.0 - x;
                sign = -sign;
            }
            if (x > 90.0) {
                x = 180.0 - x;
                sign = -sign;
            }
            const half = 45.0 * runtimeOne();
            const result = if (cotangent)
                sign * ((cosdQ1(x) / sindQ1(x)) / (cosdQ1(half) / sindQ1(half)))
            else
                sign * ((sindQ1(x) / cosdQ1(x)) / (sindQ1(half) / cosdQ1(half)));
            return .{ .float8 = if (result == 0) 0 else result };
        }

        /// dsind / dcosd: reduce to [0, 90] degrees, then sind_q1 / cosd_q1
        /// (exact at 30, 45 multiples' standard values).
        fn degreeTrig(func: ast.Func, input: f64) Error!V.Cell {
            if (input != input) return .{ .float8 = nan() };
            if (float_text.isInf(input)) return error.NumericValueOutOfRange;
            var x = @rem(input, 360.0);
            var sign: f64 = 1.0;
            if (func == .sind) {
                if (x < 0) {
                    x = -x;
                    sign = -sign;
                }
                if (x > 180.0) {
                    x = 360.0 - x;
                    sign = -sign;
                }
                if (x > 90.0) x = 180.0 - x;
                return .{ .float8 = sign * sindQ1(x) };
            }
            if (x < 0) x = -x;
            if (x > 180.0) x = 360.0 - x;
            if (x > 90.0) {
                x = 180.0 - x;
                sign = -sign;
            }
            return .{ .float8 = sign * cosdQ1(x) };
        }

        const radians_per_degree: f64 = 0.0174532925199432957692;

        // ---- date/time ------------------------------------------------------

        fn partCell(part: times.Part) Error!V.Cell {
            return switch (part) {
                .integer => |value| .{ .numeric = NOps.fromInt(value) },
                .decimal => |decimal| .{ .numeric = try M.make(decimal.value, decimal.scale) },
                .julian => |julian| blk: {
                    const day = NOps.fromInt(julian.day);
                    const fraction = try NOps.div(&NOps.fromInt(julian.time), &NOps.fromInt(86400000000));
                    break :blk .{ .numeric = try NOps.add(&day, &fraction) };
                },
                .float => |value| .{ .float8 = value },
                .infinity => |positive| .{ .numeric = .{ .special = if (positive) .pinf else .ninf } },
                .none => .null_value,
            };
        }

        /// date_part's double precision form of a part.
        fn floatPart(part: times.Part) V.Cell {
            return switch (part) {
                .integer => |value| .{ .float8 = @floatFromInt(value) },
                .decimal => |decimal| .{ .float8 = @as(f64, @floatFromInt(decimal.value)) / (if (decimal.scale == 3) @as(f64, 1000.0) else 1000000.0) },
                .julian => |julian| .{ .float8 = @as(f64, @floatFromInt(julian.day)) + @as(f64, @floatFromInt(julian.time)) / 1000000.0 / 86400.0 },
                .float => |value| .{ .float8 = value },
                .infinity => |positive| .{ .float8 = if (positive) float_text.inf(f64) else -float_text.inf(f64) },
                .none => .null_value,
            };
        }

        fn offsetSeconds(local: i64, utc: i64) i64 {
            return @divTrunc(local - utc, 1000000);
        }

        fn temporalValue(ctx: *const E.Context, n: *const ast.Node, cells: *const [max_args]V.Cell, count: usize) Error!V.Cell {
            var zone = &ctx.session.zone;
            switch (n.func) {
                .extract, .extract_tz, .date_part, .date_part_tz => {
                    const numeric_result = n.func == .extract or n.func == .extract_tz;
                    const field = times.decodeField(textOf(&cells[0]), true);
                    const part: times.Part = switch (cells[1]) {
                        .date => |days| times.datePart(field, days) catch |err| return unitFailure(ctx, err, textOf(&cells[0]), "date"),
                        .timestamp => |us| times.timestampPart(field, us, @as(i128, us) + 946684800000000, null, numeric_result) catch |err| return unitFailure(ctx, err, textOf(&cells[0]), "timestamp without time zone"),
                        .timestamptz => |us| blk: {
                            const local = if (temporal.finiteTimestamp(us)) temporal.toLocal(zone, us) else us;
                            break :blk times.timestampPart(field, local, @as(i128, us) + 946684800000000, offsetSeconds(local, us), numeric_result) catch |err| return unitFailure(ctx, err, textOf(&cells[0]), "timestamp with time zone");
                        },
                        .interval => |span| times.intervalPart(field, span, numeric_result) catch |err| return unitFailure(ctx, err, textOf(&cells[0]), "interval"),
                        .time => |us| times.timePart(field, us, null, numeric_result) catch |err| return unitFailure(ctx, err, textOf(&cells[0]), "time without time zone"),
                        .timetz => |value| times.timePart(field, value.us, value.zone, numeric_result) catch |err| return unitFailure(ctx, err, textOf(&cells[0]), "time with time zone"),
                        else => unreachable,
                    };
                    // A result wider than this build's numeric: PostgreSQL's
                    // numeric overflow ("value out of range: overflow").
                    return if (numeric_result) partCell(part) catch |err| {
                        if (err != error.NumericCapacity) return err;
                        if (ctx.session.report) |report| _ = report.begin(error.NumericValueOutOfRange).message("value out of range: overflow", .{});
                        return error.NumericValueOutOfRange;
                    } else floatPart(part);

                },
                .date_trunc, .date_trunc_tz => {
                    const field = times.decodeField(textOf(&cells[0]), false);
                    var named_zone: temporal.Zone = .{};
                    if (count == 3) {
                        try Io.resolveZoneName(textOf(&cells[2]), ctx.session, &named_zone);
                        zone = &named_zone;
                    }
                    switch (cells[1]) {
                        .interval => |span| return .{ .interval = times.truncateInterval(field, span) catch |err| {
                            // interval_trunc: weeks do not divide months.
                            const failure = unitFailure(ctx, err, textOf(&cells[0]), "interval");
                            if (err == error.UnsupportedStatement and field == .week) if (ctx.session.report) |report| if (report.describes(err)) {
                                report.print(.detail, "Months usually have fractional weeks.", .{});
                            };
                            return failure;
                        } },

                        .timestamp, .timestamptz => |us| {
                            const zoned = cells[1] == .timestamptz;
                            if (!temporal.finiteTimestamp(us)) {
                                var ignored = false;
                                _ = times.truncate(field, 0, &ignored) catch |err| return unitFailure(ctx, err, textOf(&cells[0]), if (zoned) "timestamp with time zone" else "timestamp without time zone");
                                return cells[1];
                            }
                            const local = if (zoned) temporal.toLocal(zone, us) else us;
                            var whole_days = false;
                            const truncated = times.truncate(field, local, &whole_days) catch |err| return unitFailure(ctx, err, textOf(&cells[0]), if (zoned) "timestamp with time zone" else "timestamp without time zone");
                            if (!zoned) return .{ .timestamp = truncated };
                            // Units of a day or more re-resolve the zone offset
                            // (DetermineTimeZoneOffset); smaller ones keep it.
                            const utc = if (whole_days) try temporal.toUtc(zone, truncated) else truncated - (local - us);
                            return .{ .timestamptz = utc };
                        },
                        else => unreachable,
                    }
                },
                .date_bin => return switch (cells[1]) {
                    .timestamp => |stamp| .{ .timestamp = times.dateBin(cells[0].interval, stamp, cells[2].timestamp) catch |err| return dateBinFailure(ctx, err, &cells[0].interval, stamp, cells[2].timestamp) },
                    .timestamptz => |stamp| .{ .timestamptz = times.dateBin(cells[0].interval, stamp, cells[2].timestamptz) catch |err| return dateBinFailure(ctx, err, &cells[0].interval, stamp, cells[2].timestamptz) },
                    else => unreachable,
                },

                .age, .age_tz => {
                    const zoned = n.func == .age_tz and (cells[0] == .timestamptz);
                    var first: i64 = undefined;
                    var second: i64 = undefined;
                    if (count == 1) {
                        // age(x) = age(current_date at midnight, x).
                        const now = ctx.session.transaction_us orelse return error.ClockUnavailable;
                        const today = temporal.timestampToDate(temporal.toLocal(zone, now));
                        const midnight = try temporal.dateToTimestamp(today);
                        first = midnight;
                        second = if (cells[0] == .timestamptz) localOf(zone, cells[0].timestamptz) else cells[0].timestamp;
                    } else if (zoned) {
                        first = localOf(zone, cells[0].timestamptz);
                        second = localOf(zone, cells[1].timestamptz);
                    } else {
                        first = cells[0].timestamp;
                        second = cells[1].timestamp;
                    }
                    return .{ .interval = try times.age(first, second) };
                },
                .justify_days => return .{ .interval = try times.justifyDays(cells[0].interval) },
                .justify_hours => return .{ .interval = try times.justifyHours(cells[0].interval) },
                .justify_interval => return .{ .interval = try times.justifyInterval(cells[0].interval) },
                .make_date => return .{ .date = try makeDate(ctx, cells[0].integer, cells[1].integer, cells[2].integer) },
                .make_time => return .{ .time = try makeTime(ctx, cells[0].integer, cells[1].integer, cells[2].float8) },
                .make_timestamp => return .{ .timestamp = try makeTimestamp(ctx, cells[0].integer, cells[1].integer, cells[2].integer, cells[3].integer, cells[4].integer, cells[5].float8) },
                .make_timestamptz => {
                    const local = try makeTimestamp(ctx, cells[0].integer, cells[1].integer, cells[2].integer, cells[3].integer, cells[4].integer, cells[5].float8);
                    const utc = if (count == 7) try saneZoneUtc(ctx, local, textOf(&cells[6])) else temporal.toUtc(zone, local) catch return timestampRange(ctx);
                    if (!temporal.validTimestamp(utc)) return timestampRange(ctx);
                    return .{ .timestamptz = utc };
                },
                // timestamptz_pl_interval[_at_zone] / timestamptz_mi_interval[_at_zone].
                .date_add, .date_subtract => {
                    const span = if (n.func == .date_subtract) try temporal.negateInterval(cells[1].interval) else cells[1].interval;
                    var named: temporal.Zone = .{};
                    if (count == 3) try Io.resolveZoneName(textOf(&cells[2]), ctx.session, &named);
                    const at = if (count == 3) &named else zone;
                    return .{ .timestamptz = temporal.timestamptzPlus(cells[0].timestamptz, span, at) catch return timestampRange(ctx) };
                },
                .isfinite => return .{ .boolean = switch (cells[0]) {
                    .date => |days| temporal.finiteDate(days),
                    .timestamp, .timestamptz => |us| temporal.finiteTimestamp(us),
                    .interval => |span| temporal.finiteInterval(span),
                    else => true,
                } },
                else => unreachable,
            }
        }

        /// A duration supplies the second endpoint through the existing
        /// datetime addition rules, including the TIME wrap at midnight.
        fn finishPeriod(ctx: *const E.Context, start: *const V.Cell, end: *V.Cell) Error!void {
            if (end.* != .interval) return;
            const duration = end.interval;
            end.* = switch (start.*) {
                .null_value => .null_value,
                .timestamp => |us| .{ .timestamp = try temporal.timestampPlus(us, duration) },
                .timestamptz => |us| .{ .timestamptz = try temporal.timestamptzPlus(us, duration, &ctx.session.zone) },
                .time => |us| if (temporal.finiteInterval(duration)) V.Cell{ .time = time_of_day.plus(us, duration, false) } else return error.DatetimeFieldOverflow,
                else => unreachable,
            };
        }

        const Period = struct {
            start: *const V.Cell,
            end: ?*const V.Cell,

            fn ordered(start: *const V.Cell, end: *const V.Cell) ?Period {
                if (start.* == .null_value) {
                    if (end.* == .null_value) return null;
                    return .{ .start = end, .end = null };
                }
                if (end.* == .null_value) return .{ .start = start, .end = null };
                return if (V.compare(start, end) > 0)
                    .{ .start = end, .end = start }
                else
                    .{ .start = start, .end = end };
            }

            fn overlapsLater(earlier: Period, later: Period) V.Cell {
                const end = earlier.end orelse return .null_value;
                if (V.compare(later.start, end) < 0) return .{ .boolean = true };
                return if (later.end == null) .null_value else .{ .boolean = false };
            }
        };

        /// Half-open periods and single instants with PostgreSQL's NULL rules.
        fn overlaps(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            var cells: [4]V.Cell = undefined;
            var item = n.b;
            for (&cells) |*cell| {
                cell.* = try E.eval(ctx, item);
                item = node(ctx, item).next;
            }
            try finishPeriod(ctx, &cells[0], &cells[1]);
            try finishPeriod(ctx, &cells[2], &cells[3]);
            const left = Period.ordered(&cells[0], &cells[1]) orelse return .null_value;
            const right = Period.ordered(&cells[2], &cells[3]) orelse return .null_value;
            return switch (V.compare(left.start, right.start)) {
                -1 => left.overlapsLater(right),
                1 => right.overlapsLater(left),
                else => if (left.end == null or right.end == null) .null_value else .{ .boolean = true },
            };
        }

        /// EXTRACT / date_part / date_trunc unit errors: 'unit "x" not
        /// supported for type T' (0A000) or 'not recognized' (22023), the
        /// unit lower-cased as PostgreSQL's downcase_truncate_identifier.
        noinline fn unitFailure(ctx: *const E.Context, err: Error, unit: []const u8, type_name: []const u8) Error {
            const report = ctx.session.report orelse return err;
            var low: [63]u8 = undefined;
            const len = @min(unit.len, low.len);
            for (unit[0..len], 0..) |c, i| low[i] = if (c >= 'A' and c <= 'Z') c + 32 else c;
            switch (err) {
                error.UnsupportedStatement => _ = report.begin(err).message("unit \"{s}\" not supported for type {s}", .{ low[0..len], type_name }),
                error.InvalidParameterValue => _ = report.begin(err).message("unit \"{s}\" not recognized for type {s}", .{ low[0..len], type_name }),
                else => {},
            }
            return err;
        }

        /// make_date: ValidateDate with BC for negative years; the
        /// message shows the fields as ValidateDate left them.
        fn makeDate(ctx: *const E.Context, year_in: i64, month: i64, day: i64) Error!i32 {
            var year = year_in;
            const report = ctx.session.report;
            if (year < 0) {
                if (year == -2147483648) return dateField(report, year, month, day);
                year = -year;
                if (year <= 0) return dateField(report, year, month, day);
                year = -(year - 1);
            } else if (year <= 0) return dateField(report, year, month, day);
            if (month < 1 or month > 12 or day < 1 or day > 31 or day > temporal.monthLength(year, month)) return dateField(report, year, month, day);
            if (!datetime_decode.validJulian(year, month)) return dateRange(report, year, month, day);
            const days = datetime_decode.date2j(year, month, day) - datetime_decode.postgres_epoch_jdate;
            if (!temporal.validDate(days)) return dateRange(report, year, month, day);
            return @intCast(days);
        }

        noinline fn dateField(report: ?*messages.Report, year: i64, month: i64, day: i64) Error {
            if (report) |r| _ = r.begin(error.DatetimeFieldOverflow).message("date field value out of range: {d}-{s}-{s}", .{ year, twoDigits(month).slice(), twoDigits(day).slice() });
            return error.DatetimeFieldOverflow;
        }

        noinline fn dateRange(report: ?*messages.Report, year: i64, month: i64, day: i64) Error {
            if (report) |r| _ = r.begin(error.DatetimeFieldOverflow).message("date out of range: {d}-{s}-{s}", .{ year, twoDigits(month).slice(), twoDigits(day).slice() });
            return error.DatetimeFieldOverflow;
        }

        noinline fn timestampRange(ctx: *const E.Context) Error {
            if (ctx.session.report) |r| _ = r.begin(error.DatetimeFieldOverflow).message("timestamp out of range", .{});
            return error.DatetimeFieldOverflow;
        }

        const Short = struct {
            bytes: [24]u8 = undefined,
            len: usize = 0,
            fn slice(self: *const Short) []const u8 {
                return self.bytes[0..self.len];
            }
        };

        /// printf "%02d".
        fn twoDigits(value: i64) Short {
            var out: Short = .{};
            const text = std.fmt.bufPrint(&out.bytes, "{d}", .{value}) catch unreachable;
            if (text.len == 1) {
                out.bytes[1] = out.bytes[0];
                out.bytes[0] = '0';
                out.len = 2;
            } else out.len = text.len;
            return out;
        }

        /// printf "%02g": six significant digits, trailing zeros dropped.
        fn twoDigitsG(value: f64) Short {
            var out: Short = .{};
            if (value != value) {
                @memcpy(out.bytes[0..3], "nan");
                out.len = 3;
                return out;
            }
            if (value == 0) {
                @memcpy(out.bytes[0..2], "00");
                out.len = 2;
                return out;
            }
            var probe: [64]u8 = undefined;
            const sci = std.fmt.bufPrint(&probe, "{e:.5}", .{value}) catch return out;
            const e_at = std.mem.indexOfScalar(u8, sci, 'e') orelse return out;
            const exponent = std.fmt.parseInt(i32, sci[e_at + 1 ..], 10) catch 0;
            var text: []const u8 = undefined;
            var buf: [48]u8 = undefined;
            if (exponent >= -4 and exponent < 6) {
                text = std.fmt.bufPrint(&buf, "{d:.[1]}", .{ value, @as(usize, @intCast(5 - exponent)) }) catch return out;
                if (std.mem.indexOfScalar(u8, text, '.') != null) {
                    while (text[text.len - 1] == '0') text = text[0 .. text.len - 1];
                    if (text[text.len - 1] == '.') text = text[0 .. text.len - 1];
                }
            } else {
                var mantissa = sci[0..e_at];
                if (std.mem.indexOfScalar(u8, mantissa, '.') != null) {
                    while (mantissa[mantissa.len - 1] == '0') mantissa = mantissa[0 .. mantissa.len - 1];
                    if (mantissa[mantissa.len - 1] == '.') mantissa = mantissa[0 .. mantissa.len - 1];
                }
                const magnitude: u32 = @abs(exponent);
                text = std.fmt.bufPrint(&buf, "{s}e{c}{d:0>2}", .{ mantissa, @as(u8, if (exponent < 0) '-' else '+'), magnitude }) catch return out;
            }
            const negative = text[0] == '-';
            const digits = if (negative) text[1..] else text;
            if (negative) {
                out.bytes[0] = '-';
                out.len = 1;
            }
            if (text.len < 2) {
                out.bytes[out.len] = '0';
                out.len += 1;
            }
            @memcpy(out.bytes[out.len..][0..digits.len], digits);
            out.len += digits.len;
            return out;
        }

        /// float_time_overflows.
        fn timeOverflows(hour: i64, minute: i64, second: f64) bool {
            if (hour < 0 or hour > 24 or minute < 0 or minute >= 60) return true;
            if (second != second) return true;
            const micros = float_text.rint(second * 1000000.0);
            if (micros < 0 or micros > 60000000.0) return true;
            return ((hour * 60 + minute) * 60) * temporal.usecs_per_second + @as(i64, @intFromFloat(micros)) > temporal.usecs_per_day;
        }

        noinline fn timeField(report: ?*messages.Report, hour: i64, minute: i64, second: f64) Error {
            if (report) |r| _ = r.begin(error.DatetimeFieldOverflow).message("time field value out of range: {d}:{s}:{s}", .{ hour, twoDigits(minute).slice(), twoDigitsG(second).slice() });
            return error.DatetimeFieldOverflow;
        }

        /// make_time.
        fn makeTime(ctx: *const E.Context, hour: i64, minute: i64, second: f64) Error!i64 {
            if (timeOverflows(hour, minute, second)) return timeField(ctx.session.report, hour, minute, second);
            return ((hour * 60 + minute) * 60) * temporal.usecs_per_second + @as(i64, @intFromFloat(float_text.rint(second * 1000000.0)));
        }

        /// make_timestamp_internal.
        fn makeTimestamp(ctx: *const E.Context, year_in: i64, month: i64, day: i64, hour: i64, minute: i64, second: f64) Error!i64 {
            const report = ctx.session.report;
            var year = year_in;
            if (year < 0) {
                year = -year;
                year = -(year - 1);
            } else if (year == 0) return dateField(report, year_in, month, day);
            if (month < 1 or month > 12 or day < 1 or day > 31 or day > temporal.monthLength(year, month)) return dateField(report, year_in, month, day);
            if (!datetime_decode.validJulian(year, month)) return dateRange(report, year_in, month, day);
            const days = datetime_decode.date2j(year, month, day) - datetime_decode.postgres_epoch_jdate;
            if (timeOverflows(hour, minute, second)) return timeField(report, hour, minute, second);
            const time = ((hour * 60 + minute) * 60) * temporal.usecs_per_second + @as(i64, @intFromFloat(float_text.rint(second * 1000000.0)));
            const product = @mulWithOverflow(days, temporal.usecs_per_day);
            const total = @addWithOverflow(product[0], time);
            if (product[1] != 0 or total[1] != 0 or !temporal.validTimestamp(total[0])) {
                if (report) |r| _ = r.begin(error.DatetimeFieldOverflow).message("timestamp out of range: {d}-{s}-{s} {d}:{s}:{s}", .{ year_in, twoDigits(month).slice(), twoDigits(day).slice(), hour, twoDigits(minute).slice(), twoDigitsG(second).slice() });
                return error.DatetimeFieldOverflow;
            }
            return total[0];
        }

        /// parse_sane_timezone, applied: UTC microseconds of `local` in
        /// the zone named by `name`.
        fn saneZoneUtc(ctx: *const E.Context, local: i64, name: []const u8) Error!i64 {
            const report = ctx.session.report;
            if (name.len > 0 and name[0] >= '0' and name[0] <= '9') {
                if (report) |r| _ = r.begin(error.InvalidParameterValue).message("invalid input syntax for type numeric time zone: \"{s}\"", .{name})
                    .hint("Numeric time zones must have \"-\" or \"+\" as first character.", .{});
                return error.InvalidParameterValue;
            }
            var west: i32 = 0;
            if (datetime_decode.numericTimezone(name, &west)) |failure| {
                if (failure == .tzdisp_overflow) {
                    if (report) |r| _ = r.begin(error.InvalidParameterValue).message("numeric time zone \"{s}\" out of range", .{name});
                    return error.InvalidParameterValue;
                }
                if (failure != .bad_format) {
                    if (report) |r| _ = r.begin(error.InvalidParameterValue).message("time zone \"{s}\" not recognized", .{name});
                    return error.InvalidParameterValue;
                }
                const decode_ctx: datetime_decode.Context = .{ .order = ctx.session.date_style.order, .zone = &ctx.session.zone, .resolver = ctx.session.resolver };
                const abbrev = datetime_decode.timezoneAbbrevName(name, &decode_ctx);
                if (abbrev.len != 0) {
                    west = if (abbrev.dynamic) datetime_decode.abbrevOffsetLocal(name, &abbrev.zone, local) else -abbrev.offset;
                } else {
                    var zone: temporal.Zone = .{};
                    try Io.resolveZone(name, ctx.session, &zone);
                    return temporal.toUtc(&zone, local) catch timestampRange(ctx);
                }
            }
            const moved = @addWithOverflow(local, @as(i64, west) * temporal.usecs_per_second);
            if (moved[1] != 0) return timestampRange(ctx);
            return moved[0];
        }

        /// to_date / to_timestamp / to_number.
        fn formatValue(ctx: *const E.Context, n: *const ast.Node, cells: *const [max_args]V.Cell, count: usize) Error!V.Cell {
            const control = ctx.session.control;
            const report = ctx.session.report;
            const decode_ctx: datetime_decode.Context = .{ .order = ctx.session.date_style.order, .zone = &ctx.session.zone, .resolver = ctx.session.resolver };
            switch (n.func) {
                .to_date => return .{ .date = try formatting.toDate(textOf(&cells[0]), textOf(&cells[1]), &decode_ctx, report, control) },
                .to_timestamp => {
                    if (count == 1) {
                        // float8_timestamptz: NaN is its own refusal.
                        if (cells[0].float8 != cells[0].float8) {
                            if (report) |r| _ = r.begin(error.DatetimeFieldOverflow).message("timestamp cannot be NaN", .{});
                            return error.DatetimeFieldOverflow;
                        }
                        return .{ .timestamptz = try epochTimestamp(cells[0].float8) };
                    }
                    return .{ .timestamptz = try formatting.toTimestamp(textOf(&cells[0]), textOf(&cells[1]), &decode_ctx, report, control) };
                },
                .to_number => {
                    // An empty template is NULL (numeric_to_number).
                    if (textOf(&cells[1]).len == 0) return .null_value;
                    var number: formatting.Number = .{};
                    try formatting.toNumber(textOf(&cells[0]), textOf(&cells[1]), &number, report, control);
                    const text = number.slice();
                    const parsed = NOps.parse(text) catch |err| {
                        if (report) |r| _ = r.begin(error.InvalidTextRepresentation).message("invalid input syntax for type numeric: \"{s}\"", .{text});
                        return if (err == error.NumericValueOutOfRange) err else error.InvalidTextRepresentation;
                    };
                    // numeric_in with typmod (pre + post, post): round, then
                    // the integer digits must fit (22003).
                    const precision = number.precision;
                    const scale = number.scale;
                    var rounded = try NOps.round(&parsed, @intCast(scale));
                    const digits: i64 = @intCast(numeric.coefficientDigits(&rounded) -| rounded.dscale);
                    if (!rounded.isZero() and digits > precision - scale) {
                        if (report) |r| {
                            _ = r.begin(error.NumericValueOutOfRange).message("numeric field overflow", .{});
                            if (precision - scale != 0) {
                                r.print(.detail, "A field with precision {d}, scale {d} must round to an absolute value less than 10^{d}.", .{ precision, scale, precision - scale });
                            } else r.print(.detail, "A field with precision {d}, scale {d} must round to an absolute value less than 1.", .{ precision, scale });
                        }
                        return error.NumericValueOutOfRange;
                    }
                    if (number.multi != 0) {
                        // numeric_mul(result, 10 ^ -multi): an exact shift.
                        var shifted: [formatting.Number.capacity + 64]u8 = undefined;
                        var digits_buf: [formatting.Number.capacity]u8 = undefined;
                        const shown = try NOps.format(&rounded, &digits_buf);
                        rounded = try NOps.parse(try formatting.shiftDecimal(shown, number.multi, 16, &shifted));
                    }
                    return .{ .numeric = rounded };
                },
                else => unreachable,
            }
        }

        /// float8_timestamptz: Unix seconds to timestamptz (22008 for NaN or
        /// beyond the Julian timestamp range).
        fn epochTimestamp(seconds: f64) Error!i64 {
            if (seconds != seconds) return error.DatetimeFieldOverflow;
            if (float_text.isInf(seconds)) return if (seconds < 0) temporal.timestamp_no_begin else temporal.timestamp_no_end;
            // SECS_PER_DAY * (DATETIME_MIN_JULIAN or TIMESTAMP_END_JULIAN - UNIX_EPOCH_JDATE).
            if (seconds < -210866803200.0 or seconds >= 9224318016000.0) return error.DatetimeFieldOverflow;
            const micros = float_text.rint((seconds - 946684800.0) * 1000000.0);
            const result: i64 = @intFromFloat(micros);
            if (!temporal.validTimestamp(result)) return error.DatetimeFieldOverflow;
            return result;
        }

        fn localOf(zone: *const temporal.Zone, us: i64) i64 {
            return if (temporal.finiteTimestamp(us)) temporal.toLocal(zone, us) else us;
        }

        fn argumentCount(ctx: *const E.Context, n: *const ast.Node) usize {
            var count: usize = 0;
            var item = n.b;
            while (item != none) : (item = node(ctx, item).next) count += 1;
            return count;
        }

        /// concat/concat_ws: NULL arguments are skipped; each value prints
        /// through its output function (booleans as t/f). concat_ws with a
        /// NULL separator is NULL.
        /// A result longer than a cell is out of line (Io.Growing).
        fn concat(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            var separator: V.Cell = .null_value;
            var item = n.b;
            if (n.func == .concat_ws) {
                separator = try E.eval(ctx, item);
                item = node(ctx, item).next;
            }
            var result: Io.Growing = undefined;
            result.init(ctx.session);
            // Every argument is evaluated before the (non-strict) call.
            const null_separator = n.func == .concat_ws and separator == .null_value;
            var first = true;
            while (item != none) : (item = node(ctx, item).next) {
                if (n.integer == 1 and node(ctx, item).next == none) {
                    // VARIADIC array: its elements; a NULL array is NULL.
                    result.hold();
                    const array = E.eval(ctx, item) catch |err| {
                        result.discard();
                        return err;
                    };
                    result.rejoin() catch |err| return result.failure(err);
                    if (array == .null_value or null_separator) {
                        result.discard();
                        return .null_value;
                    }
                    var reader = V.Arrays.Reader.init(array.array.slice());
                    var element: V.Cell = .null_value;
                    while (reader.next(&element)) {
                        if (element == .null_value) continue;
                        if (!first and n.func == .concat_ws) result.appendCell(&separator, false, ctx.session) catch |err| return result.failure(err);
                        result.appendCell(&element, false, ctx.session) catch |err| return result.failure(err);
                        first = false;
                    }
                    break;
                }
                result.hold();
                const cell = E.eval(ctx, item) catch |err| {
                    result.discard();
                    return err;
                };
                result.rejoin() catch |err| return result.failure(err);
                if (cell == .null_value or null_separator) continue;
                if (!first and n.func == .concat_ws) result.appendCell(&separator, false, ctx.session) catch |err| return result.failure(err);
                result.appendCell(&cell, false, ctx.session) catch |err| return result.failure(err);
                first = false;
            }
            if (null_separator) {
                result.discard();
                return .null_value;
            }
            return .{ .text = try result.finish(ctx.session) };
        }
    };
}
