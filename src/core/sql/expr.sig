//! Expression evaluation over bound nodes (Layer 0, design Ã‚Â§4.1).
//!
//! Three-valued logic: AND/OR/NOT, IS [NOT] TRUE/FALSE/UNKNOWN/NULL, IN,
//! BETWEEN and LIKE follow PostgreSQL's NULL rules; WHERE keeps a row only
//! when its predicate is TRUE. Integer arithmetic is checked: int4/int8
//! overflow is IntegerOverflow (22003), division or modulo by zero is
//! DivisionByZero (22012), and text input to integer/boolean casts follows
//! int4in/int8in/boolin (22P02 on invalid input). Recursion follows the bound
//! tree, whose depth the parser limits to Config.expr_depth.
const std = @import("std");
const types = @import("types.sig");
const polymorphic = @import("polymorphic.sig");
const lexer = @import("lexer.sig");
const interval_text = @import("interval_text.sig");
const catalog = @import("catalog.sig");
const information_schema = @import("information_schema.sig");
const ast = @import("ast.sig");
const messages = @import("messages.sig");
const stack_guard = @import("stack_guard.sig");
const value_module = @import("value.sig");
const tsql_functions = @import("tsql_functions.sig");
const temporal = @import("temporal.sig");
const time_of_day = @import("time_of_day.sig");
const formatting = @import("formatting.sig");
const tzif = @import("tzif.sig");
const float_text = @import("float_text.sig");
const bytea_module = @import("bytea.sig");
const functions_builtin = @import("functions_builtin.sig");
const builtins = @import("functions_eval.sig");
const stats = @import("aggregates_stat.sig");
const array_eval = @import("array_eval.sig");
const types_ext_eval = @import("types_ext_eval.sig");
const range_eval = @import("range_eval.sig");
const network = @import("network.sig");
const geometric = @import("geometric.sig");
const xml_module = @import("xml.sig");
const xml_eval = @import("xml_eval.sig");
const json_eval = @import("json_eval.sig");
const json_sets = @import("json_sets.sig");
const regex_eval = @import("regex_eval.sig");
const regex = @import("regex.sig");
const text_search_dict = @import("text_search_dict.sig");
const unicode_case = @import("unicode_case.sig");
const flat_record = @import("flat_record.sig");
const record_module = @import("record.sig");
const catalog_objects = @import("catalog_objects.sig");
const encoding_module = @import("encoding.sig");
const Error = types.Error;
const none = ast.none;

fn space(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\r' or byte == '\n' or byte == 0x0b or byte == 0x0c;
}

fn trim(text: []const u8) []const u8 {
    var start: usize = 0;
    var end = text.len;
    while (start < end and space(text[start])) start += 1;
    while (end > start and space(text[end - 1])) end -= 1;
    return text[start..end];
}

fn digitValue(byte: u8) ?u8 {
    if (byte >= '0' and byte <= '9') return byte - '0';
    if (byte >= 'a' and byte <= 'f') return byte - 'a' + 10;
    if (byte >= 'A' and byte <= 'F') return byte - 'A' + 10;
    return null;
}

/// PostgreSQL int4in/int8in: surrounding whitespace, an optional sign,
/// decimal or 0x/0o/0b digits with single underscores between digits.
pub fn parseInteger(input: []const u8, ty: ast.Type) Error!i64 {
    const text = trim(input);
    var index: usize = 0;
    var negative = false;
    if (index < text.len and (text[index] == '+' or text[index] == '-')) {
        negative = text[index] == '-';
        index += 1;
    }
    var base: u64 = 10;
    if (index + 1 < text.len and text[index] == '0') {
        const marker = types.lower(text[index + 1]);
        if (marker == 'x' or marker == 'o' or marker == 'b') {
            base = if (marker == 'x') 16 else if (marker == 'o') 8 else 2;
            index += 2;
        }
    }
    var magnitude: u64 = 0;
    var digits: usize = 0;
    var overflow = false;
    var previous_underscore = false;
    while (index < text.len) : (index += 1) {
        const byte = text[index];
        if (byte == '_') {
            if (previous_underscore or (digits == 0 and base == 10)) return error.InvalidTextRepresentation;
            previous_underscore = true;
            continue;
        }
        const value: u64 = digitValue(byte) orelse return error.InvalidTextRepresentation;
        if (value >= base) return error.InvalidTextRepresentation;
        previous_underscore = false;
        digits += 1;
        if (magnitude > (18446744073709551615 - value) / base) overflow = true else magnitude = magnitude * base + value;
    }
    if (digits == 0 or previous_underscore) return error.InvalidTextRepresentation;
    const limit: u64 = if (ty == .int4) 2147483648 else 9223372036854775808;
    if (overflow or magnitude > limit or (!negative and magnitude == limit)) return error.IntegerOverflow;
    if (negative) return if (magnitude == 9223372036854775808) -9223372036854775808 else -@as(i64, @intCast(magnitude));
    return @intCast(magnitude);
}

fn prefixOf(text: []const u8, word: []const u8) bool {
    if (text.len == 0 or text.len > word.len) return false;
    for (text, word[0..text.len]) |a, b| if (types.lower(a) != b) return false;
    return true;
}

/// PostgreSQL boolin: unique prefixes of true/false/yes/no, on/off (two
/// characters at least), 1 and 0, case-insensitive, whitespace trimmed.
pub fn parseBoolean(input: []const u8) Error!bool {
    const text = trim(input);
    if (text.len == 0) return error.InvalidTextRepresentation;
    switch (types.lower(text[0])) {
        't' => if (prefixOf(text, "true")) return true,
        'f' => if (prefixOf(text, "false")) return false,
        'y' => if (prefixOf(text, "yes")) return true,
        'n' => if (prefixOf(text, "no")) return false,
        'o' => if (text.len >= 2) {
            if (prefixOf(text, "on")) return true;
            if (prefixOf(text, "off")) return false;
        },
        '1' => if (text.len == 1) return true,
        '0' => if (text.len == 1) return false,
        else => {},
    }
    return error.InvalidTextRepresentation;
}

pub fn checkRange(value: i64, ty: ast.Type) Error!i64 {
    if (ty == .int4 and (value < -2147483648 or value > 2147483647)) return error.IntegerOverflow;
    if (ty == .int2 and (value < -32768 or value > 32767)) return error.NumericValueOutOfRange;
    return value;
}

pub fn arithmetic(op: ast.Op, ty: ast.Type, left: i64, right: i64) Error!i64 {
    const value: i64 = switch (op) {
        .add => blk: {
            const sum = @addWithOverflow(left, right);
            if (sum[1] != 0) return error.IntegerOverflow;
            break :blk sum[0];
        },
        .sub => blk: {
            const difference = @subWithOverflow(left, right);
            if (difference[1] != 0) return error.IntegerOverflow;
            break :blk difference[0];
        },
        .mul => blk: {
            const product = @mulWithOverflow(left, right);
            if (product[1] != 0) return error.IntegerOverflow;
            break :blk product[0];
        },
        .div => blk: {
            if (right == 0) return error.DivisionByZero;
            if (right == -1) {
                if (left == -9223372036854775808) return error.IntegerOverflow;
                break :blk -left;
            }
            break :blk @divTrunc(left, right);
        },
        .mod => blk: {
            if (right == 0) return error.DivisionByZero;
            if (right == -1) break :blk 0;
            break :blk @rem(left, right);
        },
        else => unreachable,
    };
    return checkRange(value, ty);
}

/// int2/int4/int8 bitwise operators. Shift counts are masked to the
/// operand width as on x86-64/AArch64 PostgreSQL builds (C shifts of the
/// promoted int, then truncation for int2); bits shifted out are lost.
pub fn bitwise(op: ast.Op, ty: ast.Type, left: i64, right: i64) i64 {
    return switch (op) {
        .bit_and => left & right,
        .bit_or => left | right,
        .bit_xor => left ^ right,
        .shift_left, .shift_right => if (ty == .int8) blk: {
            const count: u6 = @intCast(right & 63);
            break :blk if (op == .shift_left) left << count else left >> count;
        } else blk: {
            const count: u5 = @intCast(right & 31);
            const narrow: i32 = @intCast(left);
            const shifted: i32 = if (op == .shift_left) narrow << count else narrow >> count;
            break :blk if (ty == .int2) @as(i16, @truncate(shifted)) else shifted;
        },
        else => unreachable,
    };
}

fn utf8Length(byte: u8) usize {
    if (byte < 0xc0) return 1;
    if (byte < 0xe0) return 2;
    if (byte < 0xf0) return 3;
    return 4;
}

/// LIKE/ILIKE with PostgreSQL's default backslash escape.
pub fn like(text: []const u8, pattern: []const u8, insensitive: bool) Error!bool {
    return likeEscape(text, pattern, "\\", insensitive);
}

pub fn validateLikeEscape(escape: []const u8) Error!void {
    if (escape.len == 0) return;
    if (escape.len > 4) return error.InvalidEscapeSequence;
    // This input is exactly one scalar, not an arbitrary UTF-8 buffer.
    // Validate its lead/length before decoding so malformed input cannot reach
    // a decoder assertion. Scalar decoding also works on native SB0 backends
    // without the whole-buffer validator's vector reduction.
    const unicode = @import("std").unicode;
    const width = unicode.utf8ByteSequenceLength(escape[0]) catch return error.InvalidEscapeSequence;
    if (width != escape.len) return error.InvalidEscapeSequence;
    _ = unicode.utf8Decode(escape) catch return error.InvalidEscapeSequence;
}

fn escapeAt(pattern: []const u8, at: usize, escape: []const u8) bool {
    return escape.len != 0 and escape.len <= pattern.len - at and @import("std").mem.eql(u8, pattern[at..][0..escape.len], escape);
}

/// Empty disables escaping; otherwise escape is exactly one UTF-8 character.
/// Matching uses constant scratch and scans the original pattern directly.
pub fn likeEscape(text: []const u8, pattern: []const u8, escape: []const u8, insensitive: bool) Error!bool {
    try validateLikeEscape(escape);
    return likeMatch(text, pattern, escape, insensitive, false, null);
}

/// `ascii`: ILIKE under the C ctype of a "C", "POSIX" or ucs_basic
/// collation (B11 wave 6): lower() leaves non-ASCII characters alone.
pub fn likeMatch(text: []const u8, pattern: []const u8, escape: []const u8, insensitive: bool, ascii: bool, control: ?*types.ExecutionControl) Error!bool {
    var t: usize = 0;
    var p: usize = 0;
    var star_p: ?usize = null;
    var star_t: usize = 0;
    while (t < text.len) {
        if (control) |active| try active.checkpoint();
        if (p < pattern.len) {
            const escaped = escapeAt(pattern, p, escape);
            const byte = pattern[p];
            if (!escaped and byte == '%') {
                p += 1;
                // Collapse wildcard runs. A following trailing escape is an
                // error even when these underscores consumed the remaining text.
                while (p < pattern.len and !escapeAt(pattern, p, escape)) {
                    if (control) |active| try active.checkpoint();
                    if (pattern[p] == '%') { p += 1; continue; }
                    if (pattern[p] != '_') break;
                    if (t == text.len) return false;
                    t += @min(utf8Length(text[t]), text.len - t);
                    p += 1;
                }
                if (p == pattern.len) return true;
                if (escapeAt(pattern, p, escape) and p + escape.len == pattern.len) return error.InvalidEscapeSequence;
                star_p = p;
                star_t = t;
                continue;
            }
            if (!escaped and byte == '_') {
                t += @min(utf8Length(text[t]), text.len - t);
                p += 1;
                continue;
            }
            const literal_at = p + (if (escaped) escape.len else 0);
            if (literal_at == pattern.len) return error.InvalidEscapeSequence;
            const literal_width = @min(utf8Length(pattern[literal_at]), pattern.len - literal_at);
            const text_width = @min(utf8Length(text[t]), text.len - t);
            // ILIKE compares lower() of both sides (C.UTF-8 towlower, one
            // character for one, so per character is the same).
            const matched = if (insensitive and literal_width == 1 and text_width == 1)
                types.lower(pattern[literal_at]) == types.lower(text[t])
            else if (insensitive and ascii)
                text_width == literal_width and @import("std").mem.eql(u8, pattern[literal_at..][0..literal_width], text[t..][0..text_width])
            else if (insensitive)
                unicode_case.toLower(regex.decode(pattern, literal_at).cp) == unicode_case.toLower(regex.decode(text, t).cp)
            else text_width == literal_width and @import("std").mem.eql(u8, pattern[literal_at..][0..literal_width], text[t..][0..text_width]);
            if (matched) {
                p = literal_at + literal_width;
                t += text_width;
                continue;
            }
        }
        const resume_at = star_p orelse return false;
        if (star_t == text.len) return false;
        star_t += @min(utf8Length(text[star_t]), text.len - star_t);
        t = star_t;
        p = resume_at;
    }
    // Reaching the end of text does not examine a later trailing escape.
    while (p < pattern.len and pattern[p] == '%' and !escapeAt(pattern, p, escape)) {
        if (control) |active| try active.checkpoint();
        p += 1;
    }
    return p == pattern.len;
}

pub fn Eval(comptime config: types.Config) type {
    const V = types.Values(config);
    const Ast = ast.Ast(config);
    const Io = value_module.Io(config);
    const J = Io.Documents;
    return struct {
        pub const Row = [config.columns]V.Cell;
        pub const Session = value_module.Session;


        /// Evaluates a subquery node (scalar value, or a boolean/NULL for
        /// EXISTS and IN) for the general query engine.
        pub const Hook = struct {
            ptr: *anyopaque,
            run: *const fn (ptr: *anyopaque, ctx: *const Context, id: u16) Error!V.Cell,
            /// The name of visible column `index` of FROM item plan `plan`
            /// (a whole-row record's field names); null: none.
            column_name: ?*const fn (ptr: *anyopaque, plan: u16, index: usize) ?[]const u8 = null,
        };

        pub const Context = struct {
            source: []const u8,
            pool: *const Ast.Pool,
            /// Single-table row (simple SELECT and DML): relation 0, at least
            /// the table's column_count cells (not a config.columns array).
            row: ?[*]const V.Cell = null,
            grouping_mask:u64=0,
            /// RETURNING: the OID of the relation the row was written to
            /// (a partition through its root), for tableoid; 0: bound.
            row_tableoid: u32 = 0,
            /// RETURNING of a row an UPDATE moved to another partition: the
            /// partition its OLD image was in (relation 1); 0: row_tableoid.
            old_tableoid: u32 = 0,
            /// The row an INSERT / UPDATE is building: its per-column value
            /// expressions (none: not written), for the failing row's
            /// description (round 16, security lane).
            modified_columns: ?*const [config.columns]u16 = null,
            session: *const Session = &value_module.default_session,
            /// General engine: one row per FROM item plus the grouped row
            /// (ast.groupRelation); null is a NULL-extended row.
            tuple: [config.relations + 1]?[*]const V.Cell = @splat(null),
            /// Enclosing block's context (correlated columns, `level` > 0).
            outer: ?*const Context = null,
            hook: ?*const Hook = null,
            /// Routine frame (B11 wave 3) read by routine_param nodes; the
            /// innermost context with one wins, else Session.routine_frame.
            frame: ?*const Frame = null,
            /// The current value of each set-returning call of the select
            /// list (ProjectSet; B11 wave 5 composite lane): Exec.projectSets.
            set_values: []const SetValue = &.{},
            /// The value a chain has reached, read by the chain_carry leaf
            /// its next run starts from (evalChain).
            carry: ?*const V.Cell = null,
            /// A planning-time probe (binder planningEvalContext): what it
            /// computes may be thrown away, so it sends no NOTICE.
            planning: bool = false,
        };

        /// A set-returning call node and its value for the current row.
        pub const SetValue = struct { node: u16, value: *const V.Cell };

        /// Values of a running routine: parameters / PL/pgSQL variables and
        /// the NEW and OLD rows of a trigger (null: a NULL record).
        pub const Frame = struct {
            cells: [*]const V.Cell,
            count: usize = 0,
            new: ?*const Row = null,
            old: ?*const Row = null,
            /// Arguments still to be evaluated, when read (null: none).
            lazy: ?*LazyArguments = null,
        };

        /// The arguments of an inlined SQL function body: input p is
        /// evaluated by `value`, which fills its cell and clears bit p, at
        /// the body's first read of it.
        pub const LazyArguments = struct {
            ptr: *anyopaque,
            pending: u64,
            value: *const fn (ptr: *anyopaque, input: usize) Error!void,
        };

        /// What RoutineHook.lazy receives: the caller's context and call.
        pub const LazyCall = struct { ctx: *const Context, call: *const ast.Node };

        fn routineFrame(ctx: *const Context) ?*const Frame {
            var current: ?*const Context = ctx;
            while (current) |entry| : (current = entry.outer) {
                if (entry.frame) |frame| return frame;
            }
            const shared = ctx.session.routine_frame orelse return null;
            return @ptrCast(@alignCast(shared));
        }

        fn routineValue(ctx: *const Context, n: *const ast.Node) Error!V.Cell {
            const frame = routineFrame(ctx) orelse return error.UnsupportedStatement;
            switch (n.relation) {
                0 => {
                    if (n.integer < 0 or n.integer >= frame.count) return error.UnsupportedStatement;
                    if (frame.lazy) |lazy| if (n.integer < 64 and (lazy.pending >> @intCast(n.integer)) & 1 != 0) try lazy.value(lazy.ptr, @intCast(n.integer));
                    return frame.cells[@intCast(n.integer)];
                },
                1 => return if (frame.new) |row| row[n.column] else .null_value,
                else => return if (frame.old) |row| row[n.column] else .null_value,
            }
        }

        /// A user function call through the session's routine hook; every
        /// argument is evaluated once, left to right.
        fn routineCall(ctx: *const Context, n: *const ast.Node) Error!V.Cell {
            try stack_guard.check();
            const hook = ctx.session.routines orelse return error.UnsupportedStatement;
            if (n.insensitive) if (hook.lazy) |lazy| return lazyCall(ctx, n, hook, lazy);
            var args: [config.routine_args]V.Cell = undefined;
            var count: usize = 0;
            // Inputs taking their DEFAULT (B11 wave 4), evaluated by the hook.
            var defaulted: u64 = 0;
            var item = n.b;
            while (item != none) : (item = node(ctx, item).next) {
                if (count == args.len or count == 64) return error.ColumnCapacity;
                if (node(ctx, item).kind == .default_value) {
                    defaulted |= @as(u64, 1) << @intCast(count);
                    args[count] = .null_value;
                } else args[count] = try eval(ctx, item);
                // A row's value may be older than its type: an argument
                // before this one, or another call, can have altered it since
                // the statement was planned (binder currentRow).
                if (args[count] == .record and node(ctx, item).kind == .column) args[count] = try Io.currentValue(args[count], ctx.session);
                count += 1;
            }
            var out: V.Cell = .null_value;
            if (n.symmetric) notePolymorphic(&ctx.pool.nodes, hook, n);
            if (n.c != none) {
                // An inlined SQL body (B11 wave 4): its plan runs as a
                // correlated scalar subquery over the arguments' frame.
                const prepare = hook.prepare orelse return error.UnsupportedStatement;
                if (!try prepare(hook.ptr, @intCast(n.integer), &args, count, defaulted)) return .null_value;
                // Without a subquery runner (the row paths of INSERT /
                // UPDATE / DELETE) the body runs as nested statements under
                // the same snapshot rules (B11 wave 4).
                const run = ctx.hook orelse {
                    try hook.call(hook.ptr, @intCast(n.integer), &args, count, &out);
                    return out;
                };
                const frame: Frame = .{ .cells = &args, .count = count };
                var inner = ctx.*;
                inner.frame = &frame;
                return run.run(run.ptr, &inner, n.c);
            }
            if (defaulted != 0) {
                const call = hook.call_defaults orelse return error.UnsupportedStatement;
                try call(hook.ptr, @intCast(n.integer), &args, count, defaulted, &out);
            } else try hook.call(hook.ptr, @intCast(n.integer), &args, count, &out);
            return out;
        }

        /// A call of a SQL function PostgreSQL inlines (inline_function):
        /// the body evaluates an argument when it reads it, so the arms a
        /// CASE does not take never run.
        noinline fn lazyCall(ctx: *const Context, n: *const ast.Node, hook: anytype, lazy: anytype) Error!V.Cell {
            var count: usize = 0;
            var defaulted: u64 = 0;
            var item = n.b;
            while (item != none) : (item = node(ctx, item).next) {
                if (count == 64) return error.ColumnCapacity;
                if (node(ctx, item).kind == .default_value) defaulted |= @as(u64, 1) << @intCast(count);
                count += 1;
            }
            if (n.symmetric) notePolymorphic(&ctx.pool.nodes, hook, n);
            var out: V.Cell = .null_value;
            const call: LazyCall = .{ .ctx = ctx, .call = n };
            try lazy(hook.ptr, @intCast(n.integer), &call, count, defaulted, &out);
            return out;
        }

        /// Tells the routine hook the resolved argument types of a
        /// polymorphic call (Node.symmetric, set by the binder) before it
        /// runs (round 2, routines lane).
        pub fn notePolymorphic(nodes: anytype, hook: anytype, n: *const ast.Node) void {
            const note = hook.polymorphic orelse return;
            var arg_types: [config.routine_args]polymorphic.Arg = @splat(.{});
            var count: usize = 0;
            var item = n.b;
            while (item != none and count < arg_types.len) : (item = nodes[item].next) {
                arg_types[count] = polymorphic.known(nodes[item].ty, nodes[item].typmod);
                count += 1;
            }
            note(hook.ptr, @intCast(n.integer), &arg_types, count);
        }

        // ---- host functions (value.HostFunctionHook) ------------------------

        const HostValue = value_module.HostValue;

        /// A call of a host scalar function: its arguments evaluated in
        /// order, handed to the hook, its value converted to the call's type.
        fn hostCall(ctx: *const Context, n: *const ast.Node) Error!V.Cell {
            try stack_guard.check();
            if (n.integer >= tsql_functions.first_id) return tsqlCall(ctx, n);
            const hook = ctx.session.host_functions orelse return error.UndefinedFunction;
            var cells: [value_module.host_function_args]V.Cell = undefined;
            var values: [value_module.host_function_args]HostValue = undefined;
            var count: usize = 0;
            var item = n.b;
            while (item != none) : (item = node(ctx, item).next) {
                if (count == cells.len) return error.ColumnCapacity;
                cells[count] = try eval(ctx, item);
                count += 1;
            }
            for (cells[0..count], values[0..count]) |*cell, *slot| slot.* = try hostArgument(cell, ctx.session);
            var out: value_module.HostResult = .{};
            hook.call(hook.ptr, @intCast(n.integer), values[0..count], &out) catch |err| return hostFailure(ctx.session, err, &out);
            return hostCell(out.value, n.ty, n.typmod, ctx.session);
        }

        /// A call of the SQL Server dialect's own function (tsql_functions.sig),
        /// its result built in this frame.
        noinline fn tsqlCall(ctx: *const Context, n: *const ast.Node) Error!V.Cell {
            var cells: [8]V.Cell = undefined;
            var values: [8]HostValue = undefined;
            var count: usize = 0;
            var item = n.b;
            while (item != none) : (item = node(ctx, item).next) {
                if (count == cells.len) return error.ColumnCapacity;
                cells[count] = try eval(ctx, item);
                count += 1;
            }
            for (cells[0..count], values[0..count]) |*cell, *slot| slot.* = try hostArgument(cell, ctx.session);
            var scratch: [tsql_functions.scratch_bytes]u8 = undefined;
            var out: value_module.HostResult = .{};
            tsql_functions.call(@intCast(n.integer), values[0..count], &out, &scratch) catch |err| return hostFailure(ctx.session, err, &out);
            return hostCell(out.value, n.ty, n.typmod, ctx.session);
        }

        /// `cell` as a host value. Types without their own kind pass their
        /// text output: `cell` is replaced by that text, which the value's
        /// slice reads (the caller keeps `cell` for the call).
        pub fn hostArgument(cell: *V.Cell, session: *const Session) Error!HostValue {
            switch (cell.*) {
                .null_value => return .null_value,
                .integer => |v| return .{ .integer = v },
                .boolean => |v| return .{ .integer = @intFromBool(v) },
                .float4 => |v| return .{ .float = v },
                .float8 => |v| return .{ .float = v },
                .text, .bpchar => |*t| return .{ .text = t.slice() },
                .bytea => |*t| return .{ .bytes = t.slice() },
                .numeric => {
                    cell.* = try Io.toText(cell, false, session);
                    return .{ .numeric = cell.text.slice() };
                },
                else => {
                    cell.* = try Io.toText(cell, false, session);
                    if (cell.* != .text) return .null_value;
                    return .{ .text = cell.text.slice() };
                },
            }
        }

        /// A host's value as a cell of the call's type `ty` (text when the
        /// call's type stayed unknown): numbers and bytes directly, else
        /// through the type's input function.
        pub fn hostCell(v: HostValue, ty_in: ast.Type, typmod: i32, session: *const Session) Error!V.Cell {
            const ty: ast.Type = if (ty_in == .unknown) .text else ty_in;
            var buffer: [64]u8 = undefined;
            switch (v) {
                .null_value => return .null_value,
                .integer => |i| switch (ty) {
                    .int2, .int4, .int8 => return .{ .integer = try checkRange(i, ty) },
                    .float8 => return .{ .float8 = @floatFromInt(i) },
                    .float4 => return .{ .float4 = @floatFromInt(i) },
                    .boolean => return .{ .boolean = i != 0 },
                    else => {
                        const text = std.fmt.bufPrint(&buffer, "{d}", .{i}) catch return error.TextCapacity;
                        return hostParse(ty, typmod, text, session);
                    },
                },
                .float => |f| switch (ty) {
                    .float8 => return .{ .float8 = f },
                    .float4 => return .{ .float4 = @floatCast(f) },
                    .int2, .int4, .int8 => {
                        if (std.math.isNan(f) or @abs(f) >= 9.2e18) return error.IntegerOverflow;
                        return .{ .integer = try checkRange(@intFromFloat(@round(f)), ty) };
                    },
                    else => {
                        const text = std.fmt.bufPrint(&buffer, "{d}", .{f}) catch return error.TextCapacity;
                        return hostParse(ty, typmod, text, session);
                    },
                },
                .text, .numeric => |s| return hostParse(ty, typmod, s, session),
                .bytes => |b| switch (ty) {
                    .bytea => return .{ .bytea = try Io.textIn(b, session) },
                    else => return hostParse(ty, typmod, b, session),
                },
            }
        }

        fn hostParse(ty: ast.Type, typmod: i32, text: []const u8, session: *const Session) Error!V.Cell {
            return switch (ty) {
                .text, .varchar, .name => .{ .text = try Io.textIn(text, session) },
                else => Io.parse(ty, typmod, text, session),
            };
        }

        /// A failing host call: its message reported with its error.
        pub fn hostFailure(session: *const Session, err: Error, out: *const value_module.HostResult) Error {
            if (out.message.len != 0) if (session.report) |report| {
                _ = report.begin(err).message("{s}", .{out.message});
            };
            return err;
        }

        const null_cell: V.Cell = .null_value;

        inline fn columnOwner(ctx: *const Context, n: *const ast.Node) *const Context {
            var owner = ctx;
            var level = n.level;
            while (level != 0) : (level -= 1) owner = owner.outer.?;
            return owner;
        }

        pub fn columnRef(ctx: *const Context, n: *const ast.Node) *const V.Cell {
            const owner = columnOwner(ctx, n);
            if (owner.row) |row| if (n.relation == 0) return &row[n.column];
            const base = owner.tuple[n.relation] orelse return &null_cell;
            return &base[n.column];
        }

        pub fn textCell(bytes: []const u8) Error!V.Cell {
            if (bytes.len > config.text_bytes) return error.TextCapacity;
            var text: V.Text = .{ .len = bytes.len };
            @memcpy(text.bytes[0..bytes.len], bytes);
            return .{ .text = text };
        }

        /// Definitions usually fit inline. Wider definitions use only the
        /// caller's value region and retain its ordinary exhaustion semantics.
        pub fn renderCatalogDefinition(ptr: *anyopaque, definition: *const fn (*anyopaque, u32, bool, []u8) Error!?usize, oid: u32, pretty: bool, values: ?*types.ValueBytes) Error!V.Cell {
            var buffer: [config.text_bytes]u8 = undefined;
            const length = (definition(ptr, oid, pretty, &buffer) catch |err| {
                if (err != error.TextCapacity) return err;
                const region = values orelse return err;
                const available = region.hold();
                var written: usize = 0;
                defer region.settle(available, written);
                written = (definition(ptr, oid, pretty, available) catch |wide_err|
                    return if (wide_err == error.TextCapacity) error.WorkspaceCapacity else wide_err) orelse return .null_value;
                return .{ .text = V.Text.fromValueBytes(available[0..written]) };
            }) orelse return .null_value;
            return textCell(buffer[0..length]);
        }

        fn digitsCell(value: i64) Error!V.Cell {
            var buffer: [24]u8 = undefined;
            var index: usize = buffer.len;
            var magnitude: u64 = if (value < 0) @as(u64, @bitCast(-%value)) else @intCast(value);
            while (true) {
                index -= 1;
                buffer[index] = @intCast('0' + magnitude % 10);
                magnitude /= 10;
                if (magnitude == 0) break;
            }
            if (value < 0) {
                index -= 1;
                buffer[index] = '-';
            }
            return textCell(buffer[index..]);
        }

        /// A user type's name through the catalog hook (its own frame).
        noinline fn userTypeName(ctx: *const Context, oid: u32) Error!?V.Cell {
            const hook = ctx.session.sequences orelse return null;
            const name = hook.type_name orelse return null;
            var buffer: [config.text_bytes]u8 = undefined;
            const length = (try name(hook.ptr, oid, &buffer)) orelse return null;
            return try textCell(buffer[0..length]);
        }

        /// A user type's name with its modifier before an array's `[]`
        /// (format_type_extended's printTypmod): base types only.
        noinline fn withModifier(ctx: *const Context, oid: u32, modifier: i64, name: V.Cell) Error!V.Cell {
            const typmod = @import("std").math.cast(i32, modifier) orelse return name;
            if (typmod < 0) return name;
            const hook = ctx.session.sequences orelse return name;
            const text_fn = hook.catalog_text orelse return name;
            var suffix: [64]u8 = undefined;
            const length = (try text_fn(hook.ptr, .base_type_modifier, oid, 0, typmod, &suffix)) orelse return name;
            const text = name.text.slice();
            const at = if (@import("std").mem.endsWith(u8, text, "[]")) text.len - 2 else text.len;
            var buffer: [config.text_bytes]u8 = undefined;
            if (text.len + length > buffer.len) return error.TextCapacity;
            @memcpy(buffer[0..at], text[0..at]);
            @memcpy(buffer[at..][0..length], suffix[0..length]);
            @memcpy(buffer[at + length ..][0 .. text.len - at], text[at..]);
            return textCell(buffer[0 .. text.len + length]);
        }

        /// format_type(oid, typmod): the SQL spelling with NUMERIC(p,s) and
        /// TIMESTAMP[TZ](p) modifiers; `???` for an unknown OID.
        fn formatType(oid: i64, modifier: ?i64, quote_all: bool) Error!V.Cell {
            const data_type = if (oid >= 0 and oid <= 0xffffffff) types.typeFromOid(@intCast(oid)) else null;
            const known = data_type orelse return textCell("???");
            if (types.elementData(known)) |element| {
                // An array: its element type (with the typmod) and `[]`.
                var inner = try formatType(types.typeOid(element), modifier, quote_all);
                if (inner.text.len + 2 > config.text_bytes) return error.TextCapacity;
                @memcpy(inner.text.bytes[inner.text.len..][0..2], "[]");
                inner.text.len += 2;
                return inner;
            }
            var buffer: [64]u8 = undefined;
            var at: usize = 0;
            const typmod = modifier orelse -1;
            const append = struct {
                fn f(out: *[64]u8, position: *usize, bytes: []const u8) void {
                    @memcpy(out[position.*..][0..bytes.len], bytes);
                    position.* += bytes.len;
                }
            }.f;
            const number = struct {
                fn f(out: *[64]u8, position: *usize, value: i64) void {
                    var digits: [24]u8 = undefined;
                    var index: usize = digits.len;
                    if (value < 0) {
                        out[position.*] = '-';
                        position.* += 1;
                    }
                    var magnitude: u64 = @abs(value);
                    while (true) {
                        index -= 1;
                        digits[index] = @intCast('0' + magnitude % 10);
                        magnitude /= 10;
                        if (magnitude == 0) break;
                    }
                    append(out, position, digits[index..]);
                }
            }.f;
            switch (known) {
                .numeric => if (typmod >= 4) {
                    const packed_value = typmod - 4;
                    append(&buffer, &at, "numeric(");
                    number(&buffer, &at, (packed_value >> 16) & 0xffff);
                    append(&buffer, &at, ",");
                    // An 11-bit signed scale (B12 wave 7, RB-25).
                    number(&buffer, &at, ((packed_value & 0x7ff) ^ 1024) - 1024);
                    append(&buffer, &at, ")");
                    return textCell(buffer[0..at]);
                },
                .timestamp, .timestamptz => if (typmod >= 0) {
                    append(&buffer, &at, "timestamp(");
                    number(&buffer, &at, typmod);
                    append(&buffer, &at, if (known == .timestamp) ") without time zone" else ") with time zone");
                    return textCell(buffer[0..at]);
                },
                .time, .timetz => if (typmod >= 0) {
                    append(&buffer, &at, "time(");
                    number(&buffer, &at, typmod);
                    append(&buffer, &at, if (known == .time) ") without time zone" else ") with time zone");
                    return textCell(buffer[0..at]);
                },
                .interval => if (typmod >= 0) {
                    // intervaltypmodout: "interval year to month", "interval(3)".
                    append(&buffer, &at, "interval");
                    var qualifier: [32]u8 = undefined;
                    append(&buffer, &at, interval_text.typmodText(@intCast(typmod), &qualifier));
                    return textCell(buffer[0..at]);
                },
                .bit, .varbit => if (typmod > 0) {
                    append(&buffer, &at, if (known == .bit) "bit(" else "bit varying(");
                    number(&buffer, &at, typmod);
                    append(&buffer, &at, ")");
                    return textCell(buffer[0..at]);
                },
                .varchar, .bpchar => if (typmod > 4) {
                    append(&buffer, &at, if (known == .varchar) "character varying(" else "character(");
                    number(&buffer, &at, typmod - 4);
                    append(&buffer, &at, ")");
                    return textCell(buffer[0..at]);
                },
                else => {},
            }
            // The SQL-standard spellings are grammar productions. Other
            // built-ins use their catalog names, including forced quoting.
            const catalog_name = switch (known) {
                .boolean, .smallint, .integer32, .integer, .real, .double, .numeric, .interval, .time, .timetz,
                .timestamp, .timestamptz, .varbit, .varchar, .json, .pg_internal_char => false,
                .bit, .bpchar => modifier != null,
                else => true,
            };
            if (!catalog_name) return textCell(types.sqlTypeName(known));
            const name = types.typeInfo(known).name;
            if (!quote_all and known != .bit) return textCell(name);
            append(&buffer, &at, "\"");
            append(&buffer, &at, name);
            append(&buffer, &at, "\"");
            return textCell(buffer[0..at]);
        }

        fn aclDefault(ctx: *const Context, kind: u8, owner: u32) Error!V.Cell {
            const Acl = @import("catalog_acl.sig").Acl(V);
            const privileges = switch (kind) {
                'c' => return Acl.empty(),
                'd' => "CTc",
                'f' => "X",
                'T', 'l' => "U",
                'n' => "UC",
                'r' => if (ctx.session.postgres_version_num >= 170000) "arwdDxtm" else "arwdDxt",
                's' => "rwU",
                't' => "C",
                'F', 'S' => "U",
                'L' => "rw",
                'p' => "sA",
                else => return error.UnsupportedStatement,
            };
            const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
            const get_name = hook.catalog_text orelse return error.UnsupportedStatement;
            var buffer: [64]u8 = undefined;
            const used = try get_name(hook.ptr, .role_name, owner, 0, 0, &buffer);
            const name = if (used) |len| buffer[0..len] else @import("std").fmt.bufPrint(&buffer, "{d}", .{owner}) catch unreachable;
            const public: ?[]const u8 = switch (kind) {
                'd' => "Tc",
                'f', 'T', 'l' => privileges,
                else => null,
            };
            return Acl.catalogDefaults(name, privileges, public, ctx.session.value_bytes);
        }

        /// enum_first / enum_last / enum_range (enum.c): the type's values
        /// in sort order; each value returned must be safe to use (a label
        /// this transaction added to an older type is 55P04).
        fn enumFunction(ctx: *const Context, n: *const ast.Node) Error!V.Cell {
            const hook = ctx.session.domains orelse return error.UnsupportedStatement;
            const list = hook.enum_keys orelse return error.UnsupportedStatement;
            const type_oid: u32 = @intCast(n.integer);
            var keys: [2048]u64 = undefined;
            const count = try list(hook.ptr, type_oid, &keys);
            // Bounds of enum_range(lower, upper): NULL is open.
            var lower: ?u64 = null;
            var upper: ?u64 = null;
            if (n.func == .enum_range and n.b != none and node(ctx, n.b).next != none) {
                const bounds = [2]u16{ n.b, node(ctx, n.b).next };
                for (bounds, 0..) |id, at| {
                    const value = try eval(ctx, id);
                    const key: ?u64 = switch (value) {
                        .null_value => null,
                        .enum_value => |enum_value| enum_value.key,
                        .text => |text| try hook.enum_key(hook.ptr, type_oid, text.slice()),
                        else => return error.TypeMismatch,
                    };
                    if (at == 0) lower = key else upper = key;
                }
            }
            var first: usize = 0;
            var end: usize = count;
            if (lower) |key| {
                while (first < count and keys[first] < key) first += 1;
            }
            if (upper) |key| {
                end = first;
                while (end < count and keys[end] <= key) end += 1;
            }
            const Safe = struct {
                fn check(h: *const value_module.DomainHook, oid: u32, key: u64) Error!void {
                    var label: [256]u8 = undefined;
                    const used = try h.enum_label(h.ptr, oid, key, &label);
                    _ = try h.enum_key(h.ptr, oid, label[0..used]);
                }
            };
            switch (n.func) {
                .enum_first, .enum_last => {
                    if (count == 0) return .null_value;
                    const key = if (n.func == .enum_first) keys[0] else keys[count - 1];
                    try Safe.check(hook, type_oid, key);
                    return .{ .enum_value = .{ .type_oid = type_oid, .key = key } };
                },
                else => {
                    const total = if (end > first) end - first else 0;
                    var result: V.Text = .{};
                    var writer = try V.Arrays.Writer.begin(&result, &.{
                        .element = .enum_value, .ndim = if (total == 0) 0 else 1,
                        .dims = .{ @intCast(total), 0, 0, 0, 0, 0 },
                    });
                    for (keys[first..first + total]) |key| {
                        try Safe.check(hook, type_oid, key);
                        const cell: V.Cell = .{ .enum_value = .{ .type_oid = type_oid, .key = key } };
                        try writer.append(&cell);
                    }
                    return .{ .array = result };
                },
            }
        }

        /// Discovery functions and regclass/regtype conversions (design Ã‚Â§4.10).
        /// current_schema without the catalog hook (a detached read): the
        /// path's first built-in schema, as the session classified it.
        fn firstPathSchema(ctx: *const Context) Error!V.Cell {
            return switch (ctx.session.path_first) {
                .public => textCell("public"),
                .pg_catalog => textCell("pg_catalog"),
                .none => .null_value,
            };
        }

        fn currentSchemas(ctx: *const Context, implicit: bool) Error!V.Cell {
            const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
            const read = hook.schema_path orelse return error.UnsupportedStatement;
            var names: [value_module.schema_path_names][]const u8 = undefined;
            const count = read(hook.ptr, implicit, &names);
            var result: V.Text = .{};
            var writer = try V.Arrays.Writer.begin(&result, &.{
                .element = .name, .ndim = if (count == 0) 0 else 1,
                .dims = .{ @intCast(count), 0, 0, 0, 0, 0 },
            });
            for (names[0..count]) |name| {
                const cell = try textCell(name);
                try writer.append(&cell);
            }
            return .{ .array = result };
        }

        const encoding_names = catalog.encoding_names;

        /// satisfies_hash_partition(parent, modulus, remainder, VARIADIC
        /// "any") (partbounds.c): NULL parent, modulus, remainder or
        /// VARIADIC array is false; the modulus and remainder are checked
        /// before the parent is opened; the database checks the key.
        fn satisfiesHashPartition(ctx: *const Context, n: *const ast.Node) Error!V.Cell {
            const parent = try eval(ctx, n.b);
            const modulus_id = node(ctx, n.b).next;
            const modulus = try eval(ctx, modulus_id);
            const remainder_id = node(ctx, modulus_id).next;
            const remainder = try eval(ctx, remainder_id);
            if (parent == .null_value or modulus == .null_value or remainder == .null_value) return .{ .boolean = false };
            const problem: ?[]const u8 = if (modulus.integer <= 0)
                "modulus for hash partition must be an integer value greater than zero"
            else if (remainder.integer < 0)
                "remainder for hash partition must be an integer value greater than or equal to zero"
            else if (remainder.integer >= modulus.integer)
                "remainder for hash partition must be less than modulus"
            else
                null;
            if (problem) |text| {
                if (ctx.session.report) |report| _ = report.begin(error.InvalidParameterValue).message("{s}", .{text});
                return error.InvalidParameterValue;
            }
            const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
            const satisfies = hook.hash_partition_satisfies orelse return error.UnsupportedStatement;
            const oid: u32 = if (parent.integer < 0 or parent.integer > 0xffffffff) 0 else @intCast(parent.integer);
            var keys: [64]V.Cell = undefined;
            var key_types: [64]ast.Type = undefined;
            var count: usize = 0;
            const variadic = n.integer & functions_builtin.variadic_flag != 0;
            var item = node(ctx, remainder_id).next;
            if (variadic) {
                const array_cell = try eval(ctx, item);
                if (array_cell == .null_value) return .{ .boolean = false };
                const bytes = array_cell.array.slice();
                const element = types.typeOfData(V.Arrays.shape(bytes).element);
                var reader = V.Arrays.Reader.init(bytes);
                var cell: V.Cell = undefined;
                while (reader.next(&cell)) {
                    if (count == keys.len) return error.ProgramLimitExceeded;
                    keys[count] = cell;
                    key_types[count] = element;
                    count += 1;
                }
                // An empty array still names its element type.
                if (count == 0) key_types[0] = element;
            } else {
                while (item != none) : (item = node(ctx, item).next) {
                    if (count == keys.len) return error.ProgramLimitExceeded;
                    keys[count] = try eval(ctx, item);
                    key_types[count] = node(ctx, item).ty;
                    count += 1;
                }
            }
            return .{ .boolean = try satisfies(hook.ptr, oid, modulus.integer, remainder.integer, @ptrCast(&keys), key_types[0..count], variadic) };
        }

        /// `name(modifiers)`: the name before the modifiers.
        fn modifiedTypeName(text: []const u8) ?[]const u8 {
            const trimmed = std.mem.trim(u8, text, " \t\r\n");
            const open = std.mem.indexOfScalar(u8, trimmed, '(') orelse return null;
            if (trimmed.len == 0 or trimmed[trimmed.len - 1] != ')' or open == 0) return null;
            return std.mem.trim(u8, trimmed[0..open], " \t\r\n");
        }

        fn catalogValue(ctx: *const Context, n: *const ast.Node) Error!V.Cell {
            switch (n.func) {
                .current_database => return textCell(ctx.session.database),
                // Read at bind time (binder regTypmodCall).
                .to_regtypemod => return if (n.planned_null) .null_value else .{ .integer = n.integer },
                .version => return switch (ctx.session.postgres_version_num) {
                    160000 => textCell(if (config.product.len == 0) catalog.pg16_version_text else comptime catalog.productVersionText(config.product, "16.0")),
                    180007 => textCell(if (config.product.len == 0) catalog.version_text else comptime catalog.productVersionText(config.product, catalog.server_version)),
                    else => error.InvalidParameterValue,
                },
                // The first schema of the search path (ddl-dml, wave 4).
                .current_schema => {
                    const hook = ctx.session.sequences orelse return firstPathSchema(ctx);
                    const read = hook.schema_path orelse return firstPathSchema(ctx);
                    var names: [value_module.schema_path_names][]const u8 = undefined;
                    return if (read(hook.ptr, false, &names) == 0) .null_value else textCell(names[0]);
                },
                else => {},
            }
            const first = try eval(ctx, n.b);
            if (first == .null_value) return .null_value;
            switch (n.func) {
                .current_schemas => return currentSchemas(ctx, first.boolean),
                .pg_encoding_to_char => {
                    const id = first.integer;
                    return textCell(if (id >= 0 and id < encoding_names.len) encoding_names[@intCast(id)] else "");
                },
                .acldefault => {
                    const owner = try eval(ctx, node(ctx, n.b).next);
                    if (owner == .null_value) return .null_value;
                    return aclDefault(ctx, first.pg_internal_char, @intCast(owner.integer));
                },
                .pg_get_userbyid => {
                    const role: u32 = @intCast(first.integer);
                    const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
                    const get_name = hook.catalog_text orelse return error.UnsupportedStatement;
                    var buffer: [64]u8 = undefined;
                    if (try get_name(hook.ptr, .role_name, role, 0, 0, &buffer)) |used| {
                        return textCell(buffer[0..used]);
                    }
                    const unknown = @import("std").fmt.bufPrint(&buffer, "unknown (OID={d})", .{role}) catch unreachable;
                    return textCell(unknown);
                },
                .pg_tablespace_location => return switch (first.integer) {
                    0, catalog.default_tablespace, catalog.global_tablespace => textCell(""),
                    else => error.UndefinedFile,
                },
                .pg_table_is_visible => {
                    const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
                    const visible = hook.relation_visible orelse return error.UnsupportedStatement;
                    return if (visible(hook.ptr, @intCast(first.integer))) |found| boolCell(found) else .null_value;
                },
                .pg_function_is_visible => {
                    const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
                    const visible = hook.function_visible orelse return error.UnsupportedStatement;
                    return if (visible(hook.ptr, @intCast(first.integer))) |found| boolCell(found) else .null_value;
                },
                .pg_type_is_visible => {
                    const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
                    const visible = hook.type_visible orelse return error.UnsupportedStatement;
                    return if (visible(hook.ptr, @intCast(first.integer & 0xffff_ffff))) |found| boolCell(found) else .null_value;
                },
                .to_regtype, .regtype_in => {
                    if (n.func == .regtype_in) try value_module.regtypeNameCheck(ctx.session, first.text.slice());
                    if (types.typeByName(first.text.slice())) |data_type| return .{ .integer = types.typeOid(data_type) };
                    // A built-in name with type modifiers (`varchar(32)`):
                    // parseTypeString's type, without the typmod.
                    if (modifiedTypeName(first.text.slice())) |base| if (types.typeByName(base)) |data_type| return .{ .integer = types.typeOid(data_type) };
                    // A user type (composite lane).
                    if (ctx.session.sequences) |hook| if (hook.type_oid) |lookup| {
                        const found = lookup(hook.ptr, first.text.slice()) catch |err| blk: {
                            if (n.func == .to_regtype) return .null_value;
                            // Not a user type: the catalog-only names and
                            // typenameTypeId's message below.
                            if (err != error.UndefinedObject) return err;
                            break :blk null;
                        };
                        if (found) |oid| return .{ .integer = oid };
                    };
                    // Catalog-only types (regclass, regnamespace, regrole, ...).
                    if (types.regtypeInput(first.text.slice())) |oid| return .{ .integer = oid } else |_| {}
                    if (n.func == .to_regtype) return .null_value;
                    if (ctx.session.report) |report| {
                        if (!report.active) _ = report.begin(error.UndefinedObject).message("type \"{s}\" does not exist", .{std.mem.trim(u8, first.text.slice(), " \t\r\n")});
                    }
                    return error.UndefinedObject;
                },
                .to_regproc => {
                    const oid = (try value_module.routineOid(ctx.session, first.text.slice(), false)) orelse return .null_value;
                    return .{ .regproc = oid };
                },
                .to_regclass, .regclass_in => {
                    const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
                    const oid = try hook.call(hook.ptr, .regclass, first.text.slice(), 0, @intFromBool(n.func == .regclass_in and n.boolean), n.func == .regclass_in);
                    if (oid < 0) return .null_value;
                    return .{ .integer = oid };
                },
                .to_regnamespace, .regnamespace_in => {
                    const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
                    const lookup = hook.namespace_lookup orelse return error.UnsupportedStatement;
                    const oid = try lookup(hook.ptr, first.text.slice(), n.func == .regnamespace_in) orelse return .null_value;
                    return .{ .integer = oid };
                },
                .regtype_out => {
                    // InvalidOid prints as "-" (regtypeout).
                    if (first.integer == 0) return textCell("-");
                    const data_type = if (first.integer >= 0 and first.integer <= 0xffffffff) types.typeFromOid(@intCast(first.integer)) else null;
                    if (data_type != null) return formatType(first.integer, null, ctx.session.quote_all_identifiers);
                    if (first.integer >= 0 and first.integer <= 0xffffffff) if (ctx.session.sequences) |hook| if (hook.type_name) |name| {
                        var buffer: [config.text_bytes]u8 = undefined;
                        if (try name(hook.ptr, @intCast(first.integer), &buffer)) |length| return textCell(buffer[0..length]);
                    };
                    // Catalog and pseudo types (regtypeout's format_type_be).
                    if (first.integer > 0 and first.integer <= 0xffffffff) if (types.regtypeName(@intCast(first.integer))) |name| return textCell(name);
                    return digitsCell(first.integer);
                },
                .regclass_out => {
                    if (first.integer == 0) return textCell("-");
                    const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
                    if (first.integer >= 0 and first.integer <= 0xffffffff) {
                        const oid: u32 = @intCast(first.integer);
                        if (hook.relation_display_name) |display_name| {
                            var buffer: [config.text_bytes]u8 = undefined;
                            if (try display_name(hook.ptr, oid, &buffer)) |length| return textCell(buffer[0..length]);
                        } else {
                            var buffer: [64]u8 = undefined;
                            if (hook.relation_name(hook.ptr, oid, &buffer)) |length| return textCell(buffer[0..length]);
                        }
                    }
                    return digitsCell(first.integer);
                },
                .to_regprocedure, .regprocedure_in => {
                    const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
                    const lookup = hook.procedure_lookup orelse return error.UnsupportedStatement;
                    const oid = try lookup(hook.ptr, first.text.slice(), n.func == .regprocedure_in) orelse return .null_value;
                    return .{ .integer = oid };
                },
                .regprocedure_out => {
                    if (first.integer == 0) return textCell("-");
                    const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
                    const name = hook.procedure_name orelse return error.UnsupportedStatement;
                    var buffer: [config.text_bytes]u8 = undefined;
                    if (first.integer < 0 or first.integer > 0xffffffff) return digitsCell(first.integer);
                    const length = try name(hook.ptr, @intCast(first.integer), &buffer) orelse return digitsCell(first.integer);
                    return textCell(buffer[0..length]);
                },
                .to_regoper, .to_regoperator, .to_regcollation, .regx_in => {
                    const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
                    const lookup = hook.reg_lookup orelse return error.UnsupportedStatement;
                    const reg: ast.Reg = switch (n.func) { .to_regoper => .regoper, .to_regoperator => .regoperator, .to_regcollation => .regcollation, else => n.reg };
                    const oid = try lookup(hook.ptr, @intFromEnum(reg), first.text.slice(), n.func == .regx_in) orelse return .null_value;
                    return .{ .integer = oid };
                },
                .regx_out => {
                    const reg: ast.Reg = @enumFromInt(@as(u8, @intCast(n.integer)));
                    if (first.integer == 0) return textCell(if (reg == .regoper or reg == .regoperator) "0" else "-");
                    if (first.integer < 0 or first.integer > 0xffffffff) return digitsCell(first.integer);
                    const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
                    const name = hook.reg_name orelse return error.UnsupportedStatement;
                    var buffer: [config.text_bytes]u8 = undefined;
                    const length = try name(hook.ptr, @intFromEnum(reg), @intCast(first.integer), &buffer) orelse return digitsCell(first.integer);
                    return textCell(buffer[0..length]);
                },
                .to_regrole, .regrole_in => {
                    const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
                    const lookup = hook.reg_lookup orelse return error.UnsupportedStatement;
                    const oid = try lookup(hook.ptr, @intFromEnum(ast.Reg.regrole), first.text.slice(), n.func == .regrole_in) orelse return .null_value;
                    return .{ .integer = oid };
                },
                .regrole_out => {
                    if (first.integer == 0) return textCell("-");
                    const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
                    const name = hook.reg_name orelse return error.UnsupportedStatement;
                    var buffer: [config.text_bytes]u8 = undefined;
                    if (first.integer < 0 or first.integer > 0xffffffff) return digitsCell(first.integer);
                    const length = try name(hook.ptr, @intFromEnum(ast.Reg.regrole), @intCast(first.integer), &buffer) orelse return digitsCell(first.integer);
                    return textCell(buffer[0..length]);
                },
                .regnamespace_out => {
                    if (first.integer == 0) return textCell("-");
                    const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
                    const name = hook.namespace_name orelse return error.UnsupportedStatement;
                    var buffer: [config.text_bytes]u8 = undefined;
                    const length = try name(hook.ptr, @intCast(first.integer), &buffer) orelse return digitsCell(first.integer);
                    return textCell(buffer[0..length]);
                },
                .format_type => {
                    const second = try eval(ctx, ctx.pool.nodes[n.b].next);
                    // A user type, a table's row type (records lane) or a
                    // catalog type by name (B11 wave 6, catalog lane).
                    if (first.integer >= 0 and first.integer <= 0xffffffff and types.typeFromOid(@intCast(first.integer)) == null) {
                        const oid: u32 = @intCast(first.integer);
                        if (try userTypeName(ctx, oid)) |cell| return if (second == .null_value) cell else withModifier(ctx, oid, second.integer, cell);
                        if (types.regtypeName(oid)) |name| if (oid != 0) return textCell(name);
                    }
                    return formatType(first.integer, if (second == .null_value) null else second.integer, ctx.session.quote_all_identifiers);
                },
                .pg_get_expr => return nodeTreeExpression(ctx, n, first),
                .pg_get_indexdef => {
                    const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
                    const definition = hook.index_definition orelse return error.UnsupportedStatement;
                    const second = node(ctx, n.b).next;
                    var column: i32 = 0;
                    var pretty = false;
                    if (second != none) {
                        const column_value = try eval(ctx, second);
                        const pretty_value = try eval(ctx, node(ctx, second).next);
                        if (column_value == .null_value or pretty_value == .null_value) return .null_value;
                        column = @intCast(column_value.integer);
                        pretty = pretty_value.boolean;
                    }
                    var buffer: [config.text_bytes]u8 = undefined;
                    const oid: u32 = @intCast(first.integer);
                    const length = (definition(hook.ptr, oid, column, pretty, &buffer) catch |err| {
                        // Wider than a text cell: the statement's value
                        // region, 54000 only beyond it.
                        if (err != error.TextCapacity) return err;
                        const region = ctx.session.value_bytes orelse return err;
                        const available = region.hold();
                        var written: usize = 0;
                        defer region.settle(available, written);
                        written = (definition(hook.ptr, oid, column, pretty, available) catch |wide_err|
                            return if (wide_err == error.TextCapacity) error.WorkspaceCapacity else wide_err) orelse return .null_value;
                        return .{ .text = V.Text.fromValueBytes(available[0..written]) };
                    }) orelse return .null_value;
                    return textCell(buffer[0..length]);
                },
                .pg_get_constraintdef, .pg_get_triggerdef, .pg_get_ruledef, .pg_get_viewdef => {
                    const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
                    const definition = (switch (n.func) {
                        .pg_get_triggerdef => hook.trigger_definition,
                        .pg_get_ruledef => hook.rule_definition,
                        .pg_get_viewdef => hook.view_definition,
                        else => hook.constraint_definition,
                    }) orelse return error.UnsupportedStatement;
                    const second = node(ctx, n.b).next;
                    const pretty = if (second == none) V.Cell{ .boolean = false } else try eval(ctx, second);
                    if (pretty == .null_value) return .null_value;
                    // pg_get_viewdef_wrap: pretty, wrapping every target
                    // list entry (wrap column 0) as ruleutils.sig prints.
                    if (pretty == .integer) {
                        if (pretty.integer != 0) return error.UnsupportedStatement;
                        return renderCatalogDefinition(hook.ptr, definition, @intCast(first.integer), true, ctx.session.value_bytes);
                    }
                    return renderCatalogDefinition(hook.ptr, definition, @intCast(first.integer), pretty.boolean, ctx.session.value_bytes);
                },
                .pg_partition_root => {
                    const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
                    const lookup = hook.partition_ancestors orelse return error.UnsupportedStatement;
                    if (first.integer < 0 or first.integer > 0xffffffff) return .null_value;
                    var ancestors: [config.tables]u32 = undefined;
                    const count = try lookup(hook.ptr, @intCast(first.integer), &ancestors);
                    if (count == 0) return .null_value;
                    return .{ .integer = ancestors[count - 1] };
                },
                .pg_get_statisticsobjdef_columns, .pg_get_partkeydef, .pg_get_partition_constraintdef => {
                    const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
                    const render = switch (n.func) {
                        .pg_get_partkeydef => hook.partition_key_definition,
                        .pg_get_partition_constraintdef => hook.partition_constraint_definition,
                        else => hook.statistics_columns,
                    };
                    const definition = render orelse return error.UnsupportedStatement;
                    var buffer: [config.text_bytes]u8 = undefined;
                    const oid: u32 = @intCast(first.integer);
                    const length = (definition(hook.ptr, oid, &buffer) catch |err| {
                        // Wider than a text cell: the statement's value
                        // region, 54000 only beyond it.
                        if (err != error.TextCapacity) return err;
                        const region = ctx.session.value_bytes orelse return err;
                        const available = region.hold();
                        var written: usize = 0;
                        defer region.settle(available, written);
                        written = (definition(hook.ptr, oid, available) catch |wide_err|
                            return if (wide_err == error.TextCapacity) error.WorkspaceCapacity else wide_err) orelse return .null_value;
                        return .{ .text = V.Text.fromValueBytes(available[0..written]) };
                    }) orelse return .null_value;
                    return textCell(buffer[0..length]);
                },
                .pg_relation_is_publishable => {
                    const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
                    const publishable = hook.relation_publishable orelse return error.UnsupportedStatement;
                    return .{ .boolean = publishable(hook.ptr, @intCast(first.integer)) orelse return .null_value };
                },
                else => unreachable,
            }
        }

        /// Comments and role names through the session's catalog hook (B11
        /// wave 3). obj_description(oid) matches any catalog; the two-argument
        /// forms name the catalog (pg_class, pg_namespace, ...). Strict.
        fn objectText(ctx: *const Context, n: *const ast.Node) Error!V.Cell {
            const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
            const text_fn = hook.catalog_text orelse return error.UnsupportedStatement;
            var buffer: [config.text_bytes]u8 = undefined;
            const found = switch (n.func) {
                .current_user, .session_user => try text_fn(hook.ptr, .role_name, if (n.func == .current_user) ctx.session.role else ctx.session.session_role, 0, 0, &buffer),
                .system_user => try text_fn(hook.ptr, .system_user, 0, 0, 0, &buffer),
                else => blk: {
                    const first = try eval(ctx, n.b);
                    if (first == .null_value) return .null_value;
                    if (first.integer < 0 or first.integer > 0xffffffff) return .null_value;
                    const object: u32 = @intCast(first.integer);
                    const second_id = node(ctx, n.b).next;
                    if (second_id == none) break :blk try text_fn(hook.ptr, .description, object, 0, 0, &buffer);
                    const second = try eval(ctx, second_id);
                    if (second == .null_value) return .null_value;
                    switch (n.func) {
                        .col_description => {
                            if (second.integer < 0 or second.integer > 0x7fffffff) return .null_value;
                            break :blk try text_fn(hook.ptr, .description, object, 1259, @intCast(second.integer), &buffer);
                        },
                        else => {
                            const classoid = catalogClass(second.text.slice()) orelse return .null_value;
                            break :blk try text_fn(hook.ptr, if (n.func == .shobj_description) .shared_description else .description, object, classoid, 0, &buffer);
                        },
                    }
                },
            };
            const length = found orelse return .null_value;
            return textCell(buffer[0..length]);
        }

        /// has_*_privilege / pg_has_role through the session's catalog hook
        /// (privileges lane). Strict: a NULL argument gives NULL.
        fn privilegeInquiry(ctx: *const Context, n: *const ast.Node) Error!V.Cell {
            const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
            const check = hook.privilege orelse return error.UnsupportedStatement;
            var cells: [4]V.Cell = undefined;
            var count: usize = 0;
            var item = n.b;
            while (item != none and count < cells.len) : (item = node(ctx, item).next) {
                cells[count] = try eval(ctx, item);
                if (cells[count] == .null_value) return .null_value;
                count += 1;
            }
            if (n.func == .row_security_active) {
                const request: value_module.PrivilegeRequest = .{
                    .inquiry = .row_security,
                    .object = if (n.integer & 1 != 0) .{ .oid = cells[0].integer } else .{ .name = cells[0].text.slice() },
                    .privileges = "",
                };
                const verdict = (try check(hook.ptr, &request)) orelse return .null_value;
                return .{ .boolean = verdict };
            }
            const base: usize = if (n.func == .has_column_privilege) 3 else 2;
            if (count < base) return error.UndefinedFunction;
            const first: usize = count - base;
            const subject = struct {
                fn of(cell: *const V.Cell, numeric: bool) value_module.PrivilegeSubject {
                    return if (numeric) .{ .oid = cell.integer } else .{ .name = cell.text.slice() };
                }
            };
            const numbers: u64 = @bitCast(n.integer);
            var request: value_module.PrivilegeRequest = .{
                .inquiry = switch (n.func) {
                    .has_table_privilege => .table,
                    .has_column_privilege => .column,
                    .has_any_column_privilege => .any_column,
                    .has_schema_privilege => .schema,
                    .has_sequence_privilege => .sequence,
                    .has_type_privilege => .type_usage,
                    .has_database_privilege => .database,
                    .has_function_privilege => .function,
                    .has_language_privilege => .language,
                    .has_foreign_data_wrapper_privilege => .foreign_data_wrapper,
                    .has_server_privilege => .server,
                    .has_tablespace_privilege => .tablespace,
                    .has_parameter_privilege => .parameter,
                    .has_largeobject_privilege => .large_object,
                    else => .role,
                },
                .object = subject.of(&cells[first], numbers & (@as(u64, 1) << @intCast(first)) != 0),
                .privileges = cells[count - 1].text.slice(),
            };
            if (first == 1) request.user = subject.of(&cells[0], numbers & 1 != 0);
            if (n.func == .has_column_privilege) request.column = subject.of(&cells[first + 1], numbers & (@as(u64, 1) << @intCast(first + 1)) != 0);
            const verdict = (try check(hook.ptr, &request)) orelse return .null_value;
            return .{ .boolean = verdict };
        }

        /// makeaclitem(grantee, grantor, privileges, is_grantable): the
        /// aclitem text aclitemout writes (grantee 0 is PUBLIC; a role
        /// with no name prints as its OID). 22023 for an unknown privilege.
        fn makeAclItem(ctx: *const Context, n: *const ast.Node) Error!V.Cell {
            const CatalogAcl = @import("catalog_acl.sig");
            var cells: [4]V.Cell = undefined;
            var count: usize = 0;
            var item = n.b;
            while (item != none and count < cells.len) : (item = node(ctx, item).next) {
                cells[count] = try eval(ctx, item);
                if (cells[count] == .null_value) return .null_value;
                count += 1;
            }
            var bad: []const u8 = "";
            const mask = CatalogAcl.privilegeMask(cells[2].text.slice(), &bad) orelse {
                if (ctx.session.report) |report| _ = report.begin(error.InvalidParameterValue).message("unrecognized privilege type: \"{s}\"", .{bad});
                return error.InvalidParameterValue;
            };
            var letters: [2 * CatalogAcl.letters.len]u8 = undefined;
            var used: usize = 0;
            for (CatalogAcl.letters, 0..) |letter, bit| {
                if (mask & (@as(u32, 1) << @intCast(bit)) == 0) continue;
                letters[used] = letter;
                used += 1;
                if (cells[3].boolean) {
                    letters[used] = '*';
                    used += 1;
                }
            }
            const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
            const get_name = hook.catalog_text orelse return error.UnsupportedStatement;
            var grantee_buffer: [64]u8 = undefined;
            var grantor_buffer: [64]u8 = undefined;
            const grantee_oid: u32 = @intCast(cells[0].integer & 0xffff_ffff);
            const grantor_oid: u32 = @intCast(cells[1].integer & 0xffff_ffff);
            const grantee: []const u8 = if (grantee_oid == 0) "" else if (try get_name(hook.ptr, .role_name, grantee_oid, 0, 0, &grantee_buffer)) |len| grantee_buffer[0..len] else @import("std").fmt.bufPrint(&grantee_buffer, "{d}", .{grantee_oid}) catch unreachable;
            const grantor: []const u8 = if (try get_name(hook.ptr, .role_name, grantor_oid, 0, 0, &grantor_buffer)) |len| grantor_buffer[0..len] else @import("std").fmt.bufPrint(&grantor_buffer, "{d}", .{grantor_oid}) catch unreachable;
            var out: [256]u8 = undefined;
            return textCell(try CatalogAcl.itemText(&out, grantee, letters[0..used], grantor));
        }

        /// The catalog OID named by obj_description's second argument.
        fn catalogClass(name: []const u8) ?u32 {
            const names = [_][]const u8{ "pg_class", "pg_namespace", "pg_authid", "pg_foreign_data_wrapper", "pg_foreign_server", "pg_publication", "pg_policy", "pg_largeobject", "pg_collation" };
            const oids = [_]u32{ 1259, 2615, 1260, 2328, 1417, 6104, 3256, 2613, 3456 };
            for (names, oids) |known, oid| if (types.same(known, name)) return oid;
            // obj_description's subquery: any pg_catalog relation by name
            // (pg_proc, pg_type, pg_am, pg_operator, ...).
            for (catalog.bootstrap_relations) |relation| if (types.same(@tagName(relation.view), name)) return relation.oid;
            return null;
        }

        /// nextval/currval/setval/lastval and identity defaults through the
        /// session's sequence hook (strict: a NULL argument gives NULL).
        fn mysqlDateAdd(ctx: *const Context, n: *const ast.Node) Error!V.Cell {
            const base = try eval(ctx, n.b);
            const amount = try eval(ctx, node(ctx, n.b).next);
            if (base == .null_value or amount == .null_value) return .null_value;
            const days = switch (base) {
                .date => base.date,
                .text, .bpchar => blk: {
                    const text = if (base == .text) base.text.slice() else base.bpchar.slice();
                    if (text.len != 10 or text[4] != '-' or text[7] != '-') return error.UnsupportedStatement;
                    for (text, 0..) |byte, index| {
                        if (index != 4 and index != 7 and (byte < '0' or byte > '9')) return error.UnsupportedStatement;
                    }
                    if (types.same(text[0..4], "0000")) return error.UnsupportedStatement;
                    break :blk temporal.parseDate(text) catch return .null_value;
                },
                else => unreachable,
            };
            const earliest = temporal.dateOf(1, 1, 1);
            const latest = temporal.dateOf(9999, 12, 31);
            if (days < earliest or days > latest) return error.UnsupportedStatement;
            const result = if (n.integer == 0)
                temporal.datePlusDays(days, amount.integer) catch return .null_value
            else blk: {
                if (amount.integer < -120000 or amount.integer > 120000) return .null_value;
                const stamp = try temporal.dateToTimestamp(days);
                const shifted = temporal.timestampPlus(stamp, .{ .months = @intCast(amount.integer), .days = 0, .us = 0 }) catch return .null_value;
                break :blk @as(i32, @intCast(@divFloor(shifted, temporal.usecs_per_day)));
            };
            if (result < earliest) return error.UnsupportedStatement;
            if (result > latest) return .null_value;
            if (n.ty == .date) return .{ .date = result };
            var buffer: [10]u8 = undefined;
            return Io.parse(.bpchar, -1, temporal.formatDate(result, &buffer), ctx.session);
        }

        fn sequenceValue(ctx: *const Context, n: *const ast.Node) Error!V.Cell {
            const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
            switch (n.func) {
                .lastval => return .{ .integer = try hook.call(hook.ptr, .lastval, "", 0, 0, false) },
                .identity_next => return .{ .integer = try hook.call(hook.ptr, .identity, "", @intCast(n.integer), n.column, false) },
                else => {},
            }
            const name_cell = try eval(ctx, n.b);
            if (name_cell == .null_value) return .null_value;
            // A regclass argument (OID) names the sequence directly.
            var oid: u32 = 0;
            var name: []const u8 = "";
            if (name_cell == .integer) {
                if (name_cell.integer <= 0 or name_cell.integer > 0xffffffff) return error.TableNotFound;
                oid = @intCast(name_cell.integer);
            } else name = name_cell.text.slice();
            if (n.func == .setval) {
                const second = ctx.pool.nodes[n.b].next;
                const amount = try eval(ctx, second);
                if (amount == .null_value) return .null_value;
                var called = true;
                const third = ctx.pool.nodes[second].next;
                if (third != ast.none) {
                    const flag = try eval(ctx, third);
                    if (flag == .null_value) return .null_value;
                    called = flag.boolean;
                }
                return .{ .integer = try hook.call(hook.ptr, .setval, name, oid, amount.integer, called) };
            }
            return .{ .integer = try hook.call(hook.ptr, if (n.func == .nextval) .nextval else .currval, name, oid, 0, false) };
        }

        /// Session functions through the Database's session hook
        /// (tx-session lane). current_setting and the advisory functions
        /// are strict; set_config's NULL value resets the setting.
        fn sessionFunction(ctx: *const Context, n: *const ast.Node) Error!V.Cell {
            const hook = ctx.session.engine orelse return error.UnsupportedStatement;
            var args: [3]V.Cell = @splat(.null_value);
            var count: usize = 0;
            var item = n.b;
            while (item != ast.none and count < args.len) : (item = ctx.pool.nodes[item].next) {
                args[count] = try eval(ctx, item);
                count += 1;
            }
            var out: V.Text = .{};
            switch (n.func) {
                .pg_is_in_recovery => {
                    const reply = try hook.call(hook.ptr, .recovery_status, "", "", 0, 0, 0, &out.bytes);
                    return .{ .boolean = reply.integer != 0 };
                },
                .pg_backend_pid, .pg_trigger_depth => {
                    const reply = try hook.call(hook.ptr, if (n.func == .pg_trigger_depth) .trigger_depth else .backend_pid, "", "", 0, 0, 0, &out.bytes);
                    return .{ .integer = reply.integer };
                },
                .pg_cancel_backend, .pg_terminate_backend => {
                    if (args[0] == .null_value or (count == 2 and args[1] == .null_value)) return .null_value;
                    // PostgreSQL: "timeout" must not be negative (22003).
                    if (count == 2 and args[1].integer < 0) {
                        if (ctx.session.report) |report| _ = report.begin(error.NumericValueOutOfRange).message("\"timeout\" must not be negative", .{});
                        return error.NumericValueOutOfRange;
                    }
                    const reply = try hook.call(hook.ptr, if (n.func == .pg_cancel_backend) .cancel_backend else .terminate_backend, "", "", args[0].integer, 0, 0, &out.bytes);
                    return .{ .boolean = reply.integer != 0 };
                },
                .pg_my_temp_schema => {
                    const reply = try hook.call(hook.ptr, .my_temp_schema, "", "", 0, 0, 0, &out.bytes);
                    return .{ .integer = reply.integer };
                },
                .pg_is_other_temp_schema => {
                    if (args[0] == .null_value) return .null_value;
                    const reply = try hook.call(hook.ptr, .other_temp_schema, "", "", args[0].integer, 0, 0, &out.bytes);
                    return .{ .boolean = reply.integer != 0 };
                },
                .current_setting => {
                    if (args[0] == .null_value or (count == 2 and args[1] == .null_value)) return .null_value;
                    const missing_ok = count == 2 and args[1].boolean;
                    const reply = try hook.call(hook.ptr, .current_setting, args[0].text.slice(), "", 0, 0, if (missing_ok) 1 else 0, &out.bytes);
                    if (reply.null_value) return .null_value;
                    out.len = reply.len;
                    return .{ .text = out };
                },
                .set_config => {
                    if (args[0] == .null_value) return error.InvalidParameterValue;
                    const local = args[2] != .null_value and args[2].boolean;
                    var flags: u8 = if (local) 1 else 0;
                    if (args[1] == .null_value) flags |= 2;
                    const value = if (args[1] == .null_value) "" else args[1].text.slice();
                    const reply = try hook.call(hook.ptr, .set_config, args[0].text.slice(), value, 0, 0, flags, &out.bytes);
                    if (reply.null_value) return .null_value;
                    out.len = reply.len;
                    return .{ .text = out };
                },
                // void results (B11 wave 4): the empty text of void_out.
                .pg_notify => {
                    // Async_Notify's checks (a NULL channel is the empty name).
                    const channel = if (args[0] == .null_value) "" else args[0].text.slice();
                    if (channel.len == 0 or channel.len >= 64) {
                        if (ctx.session.report) |report| _ = report.begin(error.InvalidParameterValue).message("{s}", .{if (channel.len == 0) "channel name cannot be empty" else "channel name too long"});
                        return error.InvalidParameterValue;
                    }
                    const payload = if (args[1] == .null_value) "" else args[1].text.slice();
                    if (payload.len >= 8000) {
                        if (ctx.session.report) |report| _ = report.begin(error.InvalidParameterValue).message("payload string too long", .{});
                        return error.InvalidParameterValue;
                    }
                    _ = try hook.call(hook.ptr, .notify, args[0].text.slice(), payload, 0, 0, 0, &out.bytes);
                    return .{ .text = .{} };
                },
                .pg_advisory_unlock_all => {
                    _ = try hook.call(hook.ptr, .advisory_unlock_all, "", "", 0, 0, 0, &out.bytes);
                    return .{ .text = .{} };
                },
                else => {},
            }
            for (args[0..count]) |arg| if (arg == .null_value) return .null_value;
            var flags: u8 = 0;
            switch (n.func) {
                .pg_try_advisory_lock_shared, .pg_try_advisory_xact_lock_shared, .pg_advisory_unlock_shared, .pg_advisory_lock_shared, .pg_advisory_xact_lock_shared => flags |= 1,
                else => {},
            }
            switch (n.func) {
                .pg_try_advisory_xact_lock, .pg_try_advisory_xact_lock_shared, .pg_advisory_xact_lock, .pg_advisory_xact_lock_shared => flags |= 2,
                else => {},
            }
            if (count == 2) flags |= 4;
            const kind: value_module.SessionCall = switch (n.func) {
                .pg_advisory_unlock, .pg_advisory_unlock_shared => .advisory_unlock,
                .pg_advisory_lock, .pg_advisory_lock_shared, .pg_advisory_xact_lock, .pg_advisory_xact_lock_shared => .advisory_lock,
                else => .advisory_try_lock,
            };
            const second: i64 = if (count == 2) args[1].integer else 0;
            const reply = try hook.call(hook.ptr, kind, "", "", args[0].integer, second, flags, &out.bytes);
            if (kind == .advisory_lock) return .{ .text = .{} };
            return .{ .boolean = reply.integer != 0 };
        }

        pub fn literalText(source: []const u8, quoted: lexer.Quoted) V.Text {
            // A literal longer than a cell (value-heap lane) is a view of
            // its statement text: its value when it is raw, else its raw
            // bytes, which only diagnostics read (literalValue decodes it).
            if (quoted.len > config.text_bytes) return V.Text.fromValueBytes(source[quoted.start..quoted.end]);
            var text: V.Text = .{ .len = quoted.len };
            lexer.decodeQuoted(source, quoted, &text.bytes);
            return text;
        }

        /// Whether a literal is longer than a cell (value-heap lane).
        pub fn longLiteral(quoted: lexer.Quoted) bool {
            return quoted.len > config.text_bytes;
        }

        /// A literal's value. One longer than a cell is out of line: raw
        /// bytes (no doubled quote, escape or continuation) point into the
        /// statement text, others are decoded into the statement value
        /// region (value-heap lane).
        pub fn literalValue(ctx: *const Context, quoted: lexer.Quoted) Error!V.Text {
            if (quoted.len <= config.text_bytes) return literalText(ctx.source, quoted);
            if (quoted.end - quoted.start == quoted.len) return V.Text.fromValueBytes(ctx.source[quoted.start..quoted.end]);
            const region = Io.spillRegion(ctx.session) orelse return error.TextCapacity;
            const available = region.available();
            if (available.len < quoted.len) return error.WorkspaceCapacity;
            lexer.decodeQuoted(ctx.source, quoted, available[0..quoted.len]);
            region.used += quoted.len;
            return V.Text.fromValueBytes(available[0..quoted.len]);
        }

        pub fn appendCell(text: *V.Text, cell: *const V.Cell, verbose: bool, session: *const Session) Error!void {
            return Io.appendCell(text, cell, verbose, session);
        }

        pub fn toText(cell: *const V.Cell, verbose: bool, session: *const Session) Error!V.Cell {
            return Io.toText(cell, verbose, session);
        }

        /// CoerceToDomain of a cast's result through the Database (domains
        /// lane). Without it, only a version-1 domain (`boolean`: its fields
        /// hold its constraint) checks inline. Out of evalCompound's frame,
        /// which sits under deep wide-cell call chains.
        noinline fn coerceToDomain(ctx: *const Context, n: *const ast.Node, converted: *const V.Cell) Error!void {
            if (ctx.session.domains != null and n.nominal != 0) return value_module.checkDomain(ctx.session, n.nominal, converted);
            if (!n.boolean) return informationSchemaCheck(ctx.session, information_schema.domainOf(n.nominal) orelse information_schema.arrayDomainOf(n.nominal) orelse return, converted);
            if (converted.* == .null_value) {
                if (n.domain_not_null) return error.NotNullViolation;
            } else if (!n.domain_comparison.accepts(converted.integer, n.integer)) return error.CheckViolation;
        }

        /// An array of an array domain: every element's text read and
        /// printed as the domain's array type (the binder's nestedWord).
        noinline fn nestedArray(ctx: *const Context, n: *const ast.Node, cell: *const V.Cell) Error!V.Cell {
            if (n.nominal == 0) return cell.*;
            const base: ast.Type = @enumFromInt(n.integer >> 32);
            const typmod: i32 = @bitCast(@as(u32, @truncate(@as(u64, @bitCast(n.integer)))));
            return Io.ArrayText.nested(cell.array.slice(), base, typmod, ctx.session);
        }

        /// The CHECK of information_schema's own domains (setInformationDomain
        /// in the binder, checkDomainValue in the Database): cardinal_number's
        /// VALUE >= 0 and yes_or_no's VALUE IN ('YES', 'NO'); an array checks
        /// each element.
        pub noinline fn informationSchemaCheck(session: *const Session, domain: information_schema.Domain, cell: *const V.Cell) Error!void {
            if (domain != .number and domain != .yes_no) return;
            const holds = switch (cell.*) {
                .null_value => true,
                .array => {
                    var reader = V.Arrays.Reader.init(cell.array.slice());
                    var element: V.Cell = undefined;
                    while (reader.next(&element)) try informationSchemaCheck(session, domain, &element);
                    return;
                },
                .integer => |number| domain != .number or number >= 0,
                .text => |*text| domain != .yes_no or std.mem.eql(u8, text.slice(), "YES") or std.mem.eql(u8, text.slice(), "NO"),
                else => return error.TypeMismatch,
            };
            if (holds) return;
            const name = information_schema.domainName(domain);
            const constraint = information_schema.domainConstraint(domain);
            if (session.report) |report| _ = report.begin(error.CheckViolation)
                .message("value for domain information_schema.{s} violates check constraint \"{s}\"", .{ name, constraint })
                .schema("information_schema").datatype(name).constraint(constraint);
            return error.CheckViolation;
        }

        /// Explicit or assignment cast of a value of type `from`.
        pub fn cast(cell: V.Cell, from: ast.Type, to: ast.Type, typmod: i32, session: *const Session) Error!V.Cell {
            return Io.cast(cell, from, to, typmod, session);
        }

        /// check_collation_set and friends (42P22): a collation-aware
        /// function met two values without a collation to use.
        fn indeterminateCollation(ctx: *const Context, comptime what: []const u8) Error {
            if (ctx.session.report) |report| _ = report.begin(error.IndeterminateCollation).message("could not determine which collation to use for " ++ what, .{})
                .hint("Use the COLLATE clause to set the collation explicitly.", .{});
            return error.IndeterminateCollation;
        }

        fn node(ctx: *const Context, id: u16) *const ast.Node {
            return &ctx.pool.nodes[id];
        }

        /// Comparison of binder-compatible operands, also used by sublink folds.
        pub fn compareOp(op: ast.Op, left: *const V.Cell, right: *const V.Cell) ?bool {
            if (op == .is_distinct or op == .is_not_distinct) {
                const left_null = left.* == .null_value;
                const right_null = right.* == .null_value;
                const equal = if (left_null or right_null) left_null and right_null else V.compare(left, right) == 0;
                return if (op == .is_not_distinct) equal else !equal;
            }
            if (left.* == .null_value or right.* == .null_value) return null;
            const order = V.compare(left, right);
            return switch (op) {
                .eq => order == 0,
                .ne => order != 0,
                .lt => order < 0,
                .le => order <= 0,
                .gt => order > 0,
                .ge => order >= 0,
                else => unreachable,
            };
        }

        fn operandRef(ctx: *const Context, id: u16, scratch: *V.Cell) Error!*const V.Cell {
            const n = node(ctx, id);
            if (n.kind == .column) return columnRef(ctx, n);
            scratch.* = try eval(ctx, id);
            return scratch;
        }

        /// Same evaluation/checkpoint contract as eval, borrowing a stable row
        /// column or placing a computed value in caller-owned scratch.
        pub fn evalRef(ctx:*const Context,id:u16,scratch:*V.Cell) Error!*const V.Cell {
            const n=node(ctx,id);
            if(n.kind==.column) {
                try ctx.session.checkpoint();
                return columnRef(ctx,n);
            }
            scratch.*=try eval(ctx,id);
            return scratch;
        }

        fn boolCell(value: ?bool) V.Cell {
            return if (value) |b| .{ .boolean = b } else .null_value;
        }

        fn nullConstant(ctx: *const Context, id: u16) bool {
            const n = node(ctx, id);
            return n.kind == .null_literal or (n.kind == .cast and nullConstant(ctx, n.a));
        }

        /// text_pattern_cmp / bpchar_pattern_cmp: bytes in order, then the
        /// shorter first (a bpchar without its trailing blanks).
        fn patternOrder(a: *const V.Cell, a_ty: ast.Type, b: *const V.Cell, b_ty: ast.Type) i8 {
            const x = patternBytes(a, a_ty);
            const y = patternBytes(b, b_ty);
            const common = @min(x.len, y.len);
            for (x[0..common], y[0..common]) |p, q| if (p != q) return if (p < q) -1 else 1;
            return if (x.len < y.len) -1 else if (x.len > y.len) 1 else 0;
        }

        fn patternBytes(cell: *const V.Cell, ty: ast.Type) []const u8 {
            var bytes: []const u8 = switch (cell.*) {
                .text => |*text| text.slice(),
                .bpchar => |*text| text.slice(),
                else => "",
            };
            if (ty == .bpchar or cell.* == .bpchar) {

                while (bytes.len > 0 and bytes[bytes.len - 1] == ' ') bytes = bytes[0 .. bytes.len - 1];
            }
            return bytes;
        }

        fn patternHolds(op: ast.Op, order: i8) bool {
            return switch (op) {
                .pattern_lt => order < 0,
                .pattern_le => order <= 0,
                .pattern_gt => order > 0,
                else => order >= 0,
            };
        }

        /// record_eq / record_cmp over a column type without the operator.

        /// record_eq / record_cmp's checks of two record values: column
        /// counts, types (42804) and the fields' operators (42883).
        pub fn recordsComparable(ctx: *const Context, op: ast.Op, left: *const V.Cell, right: *const V.Cell) Error!void {
            try V.Records.comparable(left.record.slice(), right.record.slice());
            try recordOperators(ctx, op, left.record.slice(), right.record.slice());
        }

        /// record_eq / record_cmp over values of two composite types whose
        /// columns differ (binder dissimilarRecords): each column's types
        /// when the comparison reaches it, the number of columns when none
        /// decided (42804).
        noinline fn dissimilarRecords(ctx: *const Context, a: []const u8, b: []const u8) Error!void {
            var x = V.Records.Reader.init(a);
            var y = V.Records.Reader.init(b);
            var p: V.Records.Field = .{};
            var q: V.Records.Field = .{};
            var column: usize = 0;
            while (x.next(&p)) {
                column += 1;
                if (!y.next(&q)) return recordColumnCount(ctx);
                try sameRecordColumn(ctx, record_module.typeOid(a), record_module.typeOid(b), column);
                if (p.cell == .null_value and q.cell == .null_value) continue;
                if (p.cell == .null_value or q.cell == .null_value or V.compare(&p.cell, &q.cell) != 0) return;
            }
            if (y.next(&q)) return recordColumnCount(ctx);
        }

        noinline fn recordColumnCount(ctx: *const Context) Error {
            if (ctx.session.report) |report| _ = report.begin(error.TypeMismatch).message("cannot compare record types with different numbers of columns", .{});
            return error.TypeMismatch;
        }

        /// "cannot compare dissimilar column types" for column `column`
        /// (from 1) of composite types `left` and `right`, when they are.
        pub noinline fn sameRecordColumn(ctx: *const Context, left: u32, right: u32, column: usize) Error!void {
            const x = recordColumn(ctx, left, column) orelse return;
            const y = recordColumn(ctx, right, column) orelse return;
            if (x.oid == y.oid) return;
            if (ctx.session.report) |report| _ = report.begin(error.TypeMismatch)
                .message("cannot compare dissimilar column types {s} and {s} at record column {d}", .{ recordColumnType(&x), recordColumnType(&y), column });
            return error.TypeMismatch;
        }

        fn recordColumn(ctx: *const Context, oid: u32, column: usize) ?catalog_objects.CompositeField {
            var fields: catalog_objects.CompositeFields = .{ .bytes = value_module.compositeLayout(ctx.session, oid) orelse return null };
            for (1..column) |_| _ = fields.next() orelse return null;
            return fields.next();
        }

        fn recordColumnType(field: *const catalog_objects.CompositeField) []const u8 {
            const typed = types.oidType(field.oid, field.typmod) orelse return "record";
            return types.sqlTypeName(types.dataTypeOf(typed.ty));
        }

        noinline fn recordOperators(ctx: *const Context, op: ast.Op, a: []const u8, b: []const u8) Error!void {
            const equality = op == .eq or op == .ne or op == .is_distinct or op == .is_not_distinct;
            const missing = V.Records.missingOperator(a, b, equality) orelse return;
            if (ctx.session.report) |report| {
                const name = types.sqlTypeName(missing);
                if (equality)
                    _ = report.begin(error.UndefinedFunction).message("could not identify an equality operator for type {s}", .{name})
                else
                    _ = report.begin(error.UndefinedFunction).message("could not identify a comparison function for type {s}", .{name});
            }
            return error.UndefinedFunction;
        }

        fn rowTruth(ctx: *const Context, n: *const ast.Node) Error!?bool {

            if (n.a != none) return null; // Strict comparison to a NULL record.
            var unknown = false;
            var item = n.b;
            while (item != none) : (item = node(ctx, item).next) {
                try ctx.session.checkpoint();
                const pair = node(ctx, item);
                // PostgreSQL folds a strict equality against a literal NULL
                // without evaluating the other operand, even when volatile.
                if ((n.op == .eq or n.op == .ne) and (nullConstant(ctx, pair.a) or nullConstant(ctx, pair.b))) {
                    unknown = true;
                    continue;
                }
                var left_value: V.Cell = undefined; var right_value: V.Cell = undefined;
                const left = try operandRef(ctx, pair.a, &left_value);
                const right = try operandRef(ctx, pair.b, &right_value);
                switch (n.op) {
                    .is_distinct, .is_not_distinct => {
                        if (compareOp(.is_distinct, left, right).?) return n.op == .is_distinct;
                    },
                    .eq, .ne => {
                        if (compareOp(.eq, left, right)) |equal| {
                            if (!equal) return n.op == .ne;
                        } else unknown = true;
                    },
                    .lt, .le, .gt, .ge => {
                        if (left.* == .null_value or right.* == .null_value) return null;
                        const order = V.compare(left, right);
                        if (order != 0) return if (n.op == .lt or n.op == .le) order < 0 else order > 0;
                    },
                    .pattern_lt, .pattern_le, .pattern_ge, .pattern_gt => {
                        if (left.* == .null_value or right.* == .null_value) return null;
                        const order = patternOrder(left, node(ctx, pair.a).ty, right, node(ctx, pair.b).ty);
                        if (order != 0) return patternHolds(n.op, order);
                    },
                    else => unreachable,
                }
            }
            if (unknown) return null;
            return switch (n.op) { .eq, .le, .ge, .is_not_distinct, .pattern_le, .pattern_ge => true, .ne, .lt, .gt, .is_distinct, .pattern_lt, .pattern_gt => false, else => unreachable };
        }

        /// Evaluates a boolean-typed expression to TRUE, FALSE or NULL.
        pub fn truth(ctx: *const Context, id: u16) Error!?bool {
            const n = node(ctx, id);
            switch (n.kind) {
                .row_compare => return rowTruth(ctx, n),
                .row_in => {
                    var unknown = false;
                    var item = n.b;
                    while (item != none) : (item = node(ctx, item).next) {
                        try ctx.session.checkpoint();
                        if (try truth(ctx, item)) |matched| {
                            if (matched) return !n.negated;
                        } else unknown = true;
                    }
                    return if (unknown) null else n.negated;
                },
                .and_op => {
                    const left = try truth(ctx, n.a);
                    if (left == false) return false;
                    // A WHERE's own conjuncts (binder Quals.write): a NULL
                    // drops the row as FALSE does, before the next one runs.
                    if (left == null and n.distinct) return null;
                    const right = try truth(ctx, n.b);
                    if (right == false) return false;
                    if (left == null or right == null) return null;
                    return true;
                },
                .or_op => {
                    const left = try truth(ctx, n.a);
                    if (left == true) return true;
                    const right = try truth(ctx, n.b);
                    if (right == true) return true;
                    if (left == null or right == null) return null;
                    return false;
                },
                .not_op => {
                    const value = try truth(ctx, n.a);
                    return if (value) |b| !b else null;
                },
                .test_op => {
                    if (n.test_kind == .is_null or n.test_kind == .is_not_null) {
                        const arg = node(ctx, n.a);
                        if (arg.kind == .row_constructor) {
                            var item = arg.b;
                            while (item != none) : (item = node(ctx, item).next) {
                                var scratch: V.Cell = undefined;
                                const field = try evalRef(ctx, item, &scratch);
                                if ((field.* == .null_value) != (n.test_kind == .is_null)) return false;
                            }
                            return true;
                        }
                        const value = try eval(ctx, n.a);
                        // A composite value is NULL when every field is
                        // and NOT NULL when none is (ExecEvalRowNull).
                        if (value == .record) return V.Records.nullTest(value.record.slice(), n.test_kind == .is_null);
                        return (value == .null_value) == (n.test_kind == .is_null);
                    }
                    const value = try truth(ctx, n.a);
                    return switch (n.test_kind) {
                        .is_true => value == true,
                        .is_not_true => value != true,
                        .is_false => value == false,
                        .is_not_false => value != false,
                        .is_unknown => value == null,
                        .is_not_unknown => value != null,
                        .is_null, .is_not_null => unreachable,
                    };
                },
                .binary => {
                    switch (n.op) {
                        .pattern_lt, .pattern_le, .pattern_ge, .pattern_gt => {
                            const left = try eval(ctx, n.a);
                            const right = try eval(ctx, n.b);
                            if (left == .null_value or right == .null_value) return null;
                            return patternHolds(n.op, patternOrder(&left, node(ctx, n.a).ty, &right, node(ctx, n.b).ty));
                        },
                        // record_image_* (records lane): binary images.
                        .image_eq, .image_ne, .image_lt, .image_le, .image_gt, .image_ge => {
                            const left = try eval(ctx, n.a);
                            const right = try eval(ctx, n.b);
                            if (left == .null_value or right == .null_value) return null;
                            if (left != .record or right != .record) return error.TypeMismatch;
                            const a = left.record.slice();
                            const b = right.record.slice();
                            if (n.op == .image_eq or n.op == .image_ne) return try V.Records.imageEqual(a, b) == (n.op == .image_eq);
                            const order = try V.Records.imageCompare(a, b);
                            return switch (n.op) {
                                .image_lt => order < 0,
                                .image_le => order <= 0,
                                .image_gt => order > 0,
                                else => order >= 0,
                            };
                        },
                        else => {},
                    }
                    if (n.op == .text_match) {
                        const left = try eval(ctx, n.a);
                        const right = try eval(ctx, n.b);
                        if (left == .null_value or right == .null_value) return null;
                        if (n.integer == 1 or n.integer == 2) return try textMatchText(ctx, &left, &right, n.integer == 2);
                        const vector = if (left == .tsvector) left.tsvector.slice() else right.tsvector.slice();
                        const query = if (left == .tsquery) left.tsquery.slice() else right.tsquery.slice();
                        return try Io.TextSearch.matches(vector, query, ctx.session.control);
                    }
                    if (n.op == .regex_match) {
                        const subject = try eval(ctx, n.a);
                        const pattern = try eval(ctx, n.b);
                        if (subject == .null_value or pattern == .null_value) return null;
                        if (n.input_ctype == .indeterminate) return indeterminateCollation(ctx, "regular expression");
                        // bpchar ~ text reads the padded value (bpcharregexeq).
                        const bytes = if (subject == .bpchar) subject.bpchar.slice() else subject.text.slice();
                        return try regexMatch(ctx, bytes, pattern.text.slice(), .{ .icase = n.insensitive, .ascii = n.input_ctype == .c, .unicode = n.input_ctype == .unicode_fast }) != n.negated;
                    }
                    if (n.op == .eq or n.op == .ne or n.op == .lt or n.op == .le or n.op == .gt or n.op == .ge or n.op == .is_distinct or n.op == .is_not_distinct) {
                        // Column operands compare in place, without a cell copy.
                        var left_value: V.Cell = undefined;
                        var right_value: V.Cell = undefined;
                        const left = try operandRef(ctx, n.a, &left_value);
                        const right = try operandRef(ctx, n.b, &right_value);
                        // Conflicting implicit collations (B11 wave 6): 42P22
                        // when two values meet (texteq is strict).
                        if (n.input_ctype == .indeterminate and left.* != .null_value and right.* != .null_value) return indeterminateCollation(ctx, "string comparison");
                        // record_eq / record_cmp check the column counts and
                        // types of two record values (42804; records lane).
                        if (left.* == .record and right.* == .record) {
                            if (n.star) {
                                try dissimilarRecords(ctx, left.record.slice(), right.record.slice());
                                try recordOperators(ctx, n.op, left.record.slice(), right.record.slice());
                            } else try recordsComparable(ctx, n.op, left, right);
                        }
                        return compareOp(n.op, left, right);

                    }
                    if (n.op == .contains or n.op == .contained or n.op == .exists or n.op == .overlap or n.op == .over_left or n.op == .over_right or n.op == .adjacent or n.op == .within_eq or n.op == .contains_eq or n.op == .same or
                        ((n.op == .shift_left or n.op == .shift_right) and n.ty == .boolean))
                    {
                        const left = try eval(ctx, n.a);
                        const right = try eval(ctx, n.b);
                        if (left == .null_value or right == .null_value) return null;
                        if (left == .range or right == .range) return try range_eval.RangeEval(config, @This()).predicate(n.op, &left, &right);
                        if (left == .point or left == .box) return switch (n.op) {
                            .same => if (left == .point) geometric.samePoint(left.point, right.point) else geometric.sameBox(left.box, right.box),
                            .contains => geometric.containsPoint(left.box, right.point),
                            .contained => geometric.containsPoint(right.box, left.point),
                            else => geometric.overlaps(left.box, right.box),
                        };
                        if (left == .inet) return switch (n.op) {
                            .shift_left => network.within(&left.inet, &right.inet, false),
                            .within_eq => network.within(&left.inet, &right.inet, true),
                            .shift_right => network.within(&right.inet, &left.inet, false),
                            .contains_eq => network.within(&right.inet, &left.inet, true),
                            else => network.overlaps(&left.inet, &right.inet),
                        };
                        if (left == .array) return try array_eval.ArrayEval(config, @This()).containment(n.op, &left, &right, ctx.session);
                        return switch (n.op) {
                            .contains => J.contains(left.jsonb.slice(), right.jsonb.slice()),
                            .contained => J.contains(right.jsonb.slice(), left.jsonb.slice()),
                            else => J.exists(left.jsonb.slice(), right.text.slice()),
                        };
                    }
                },
                .between => {
                    // a BETWEEN b AND c is a >= b AND a <= c (PostgreSQL
                    // expands it); NOT BETWEEN is its 3VL negation.
                    const value = try eval(ctx, n.a);
                    const low = try eval(ctx, n.b);
                    if (n.input_ctype == .indeterminate and value != .null_value and low != .null_value) return indeterminateCollation(ctx, "string comparison");
                    const first = compareOp(.ge, &value, &low);
                    var result: ?bool = false;
                    if (first != false) {
                        const high = try eval(ctx, n.c);
                        const second = compareOp(.le, &value, &high);
                        result = if (second == false) false else if (first == null or second == null) null else true;
                    }
                    return if (n.negated) (if (result) |b| !b else null) else result;
                },
                .in_list => {
                    // Every list element is evaluated (PostgreSQL builds the array first).
                    const value = try eval(ctx, n.a);
                    var found = false;
                    var saw_null = value == .null_value;
                    var item = n.b;
                    while (item != none) : (item = node(ctx, item).next) {
                        const candidate = try eval(ctx, item);
                        if (n.input_ctype == .indeterminate and value != .null_value and candidate != .null_value) return indeterminateCollation(ctx, "string comparison");
                        if (compareOp(.eq, &value, &candidate)) |equal| {
                            if (equal) found = true;
                        } else saw_null = true;
                    }
                    const result: ?bool = if (found) true else if (saw_null) null else false;
                    return if (n.negated) (if (result) |b| !b else null) else result;
                },
                .like => {
                    const value = try eval(ctx, n.a);
                    const pattern = try eval(ctx, n.b);
                    var escape: V.Cell = .null_value;
                    if (n.c != none) escape = try eval(ctx, n.c);
                    // like_escape(pattern, escape) is strict independently of
                    // the outer LIKE operator, after evaluating both arguments.
                    if (pattern == .null_value or (n.c != none and escape == .null_value)) return null;
                    if (n.op == .regex_match) {
                        // SIMILAR TO: textregexeq(value, similar_to_escape(pattern, escape)).
                        var converted: [3 * config.text_bytes + 23]u8 = undefined;
                        const re = try regex.similarToRegexReported(pattern.text.slice(), if (n.c == none) null else escape.text.slice(), &converted, ctx.session.report);
                        if (value == .null_value) return null;
                        if (n.input_ctype == .indeterminate) return indeterminateCollation(ctx, "regular expression");
                        const subject = if (value == .bpchar) value.bpchar.slice() else value.text.slice();
                        return try regexMatch(ctx, subject, re, .{ .ascii = n.input_ctype == .c, .unicode = n.input_ctype == .unicode_fast }) != n.negated;
                    }
                    const escape_text: []const u8 = if (n.c == none) "\\" else if (escape == .bytea) escape.bytea.slice() else escape.text.slice();
                    try validateLikeEscape(escape_text);
                    if (value == .null_value) return null;
                    if (pattern == .bytea) return try likeMatch(value.bytea.slice(), pattern.bytea.slice(), escape_text, false, true, ctx.session.control) != n.negated;
                    if (n.input_ctype == .indeterminate) return error.IndeterminateCollation;
                    // bpchar LIKE text matches the padded value (bpcharlike).
                    const subject = if (value == .bpchar) value.bpchar.slice() else value.text.slice();
                    const matched = try likeMatch(subject, pattern.text.slice(), escape_text, n.insensitive, n.input_ctype == .c, ctx.session.control);
                    return matched != n.negated;
                },
                else => {},
            }
            const value = try eval(ctx, id);
            return switch (value) {
                .null_value => null,
                .boolean => |b| b,
                else => unreachable,
            };
        }

        /// length(tsvector), strip, setweight, tsvector_to_array,
        /// array_to_tsvector, ts_delete, ts_filter and numnode.
        fn textSearchUtility(ctx: *const Context, n: *const ast.Node) Error!V.Cell {
            const TS = Io.TextSearch;
            var args: [3]V.Cell = undefined;
            var count: usize = 0;
            var item = n.b;
            while (item != none) : (item = node(ctx, item).next) {
                if (count == args.len) return error.UndefinedFunction;
                args[count] = try eval(ctx, item);
                if (args[count] == .null_value) return .null_value;
                count += 1;
            }
            var out: TS.Out = .{};
            const A = V.Arrays;
            var list: [config.text_bytes / 2 + 2]?[]const u8 = undefined;
            switch (n.func) {
                .tsvector_length => return .{ .integer = @intCast(try TS.lexemeCount(args[0].tsvector.slice())) },
                .ts_numnode => return .{ .integer = @intCast(try TS.queryItemCount(args[0].tsquery.slice())) },
                .ts_querytree => {
                    try TS.queryTree(args[0].tsquery.slice(), &out);
                    return .{ .text = try Io.textIn(out.slice(), ctx.session) };
                },
                .ts_strip => try TS.editVector(args[0].tsvector.slice(), .strip, &out),
                .ts_setweight => {
                    const weight = try TS.weightCode(args[1].pg_internal_char);
                    var only: ?[]const ?[]const u8 = null;
                    if (count == 3) {
                        const total = A.textSlices(args[2].array.slice(), &list);
                        if (total > list.len) return error.ProgramLimitExceeded;
                        only = list[0..total];
                    }
                    try TS.editVector(args[0].tsvector.slice(), .{ .setweight = .{ .weight = weight, .only = only } }, &out);
                },
                .ts_delete => {
                    var single: [1]?[]const u8 = undefined;
                    var victims: []const ?[]const u8 = undefined;
                    if (args[1] == .array) {
                        const total = A.textSlices(args[1].array.slice(), &list);
                        if (total > list.len) return error.ProgramLimitExceeded;
                        victims = list[0..total];
                    } else {
                        single[0] = args[1].text.slice();
                        victims = &single;
                    }
                    try TS.editVector(args[0].tsvector.slice(), .{ .delete = victims }, &out);
                },
                .ts_filter => {
                    var mask: u4 = 0;
                    var reader = A.Reader.init(args[1].array.slice());
                    var element: V.Cell = undefined;
                    while (reader.next(&element)) {
                        if (element == .null_value) {
                            if (ctx.session.report) |report| _ = report.begin(error.NullValueNotAllowed).message("weight array may not contain nulls", .{});
                            return error.NullValueNotAllowed;
                        }
                        mask |= @as(u4, 1) << @intCast(try TS.weightCode(element.pg_internal_char));
                    }
                    try TS.editVector(args[0].tsvector.slice(), .{ .filter = mask }, &out);
                },
                .array_to_tsvector => {
                    const total = A.textSlices(args[0].array.slice(), &list);
                    if (total > list.len) return error.ProgramLimitExceeded;
                    TS.vectorOfLexemes(list[0..total], &out) catch |err| {
                        // array_to_tsvector's refusals (22004, 2200F).
                        if (ctx.session.report) |report| switch (err) {
                            error.NullValueNotAllowed => _ = report.begin(err).message("lexeme array may not contain nulls", .{}),
                            error.ZeroLengthCharacterString => _ = report.begin(err).message("lexeme array may not contain empty strings", .{}),
                            else => {},
                        };
                        return err;
                    };
                },
                .tsvector_to_array => {
                    var vector: TS.Vector = .{};
                    const total = try TS.lexemes(args[0].tsvector.slice(), &vector);
                    var result: V.Text = .{};
                    var writer = try A.Writer.begin(&result, &.{ .element = .text, .ndim = if (total == 0) 0 else 1, .dims = .{ @intCast(total), 0, 0, 0, 0, 0 } });
                    for (0..total) |index| {
                        const cell = try textCell(TS.lexemeAt(&vector, index));
                        try writer.append(&cell);
                    }
                    return .{ .array = result };
                },
                else => return error.UnsupportedStatement,
            }
            return .{ .tsvector = try Io.textIn(out.slice(), ctx.session) };
        }

        /// The map and dictionary catalog of a text search configuration
        /// of the user's own; false when there is none (or no hook).
        pub fn userTextSearchConfig(ctx: *const Context, name: []const u8, out: *text_search_dict.UserConfig) Error!bool {
            const ts_catalog = textSearchCatalog(ctx) orelse return false;
            if ((try ts_catalog.config(ts_catalog.ptr, name, &out.mapping)) == null) return false;
            out.registry = .{ .catalog = ts_catalog };
            return true;
        }

        /// The dictionaries' view of the Database (null without the hooks).
        pub fn textSearchCatalog(ctx: *const Context) ?text_search_dict.Catalog {
            return value_module.textSearchCatalog(ctx.session);
        }

        /// to_tsvector / to_tsquery / plainto_tsquery / phraseto_tsquery.
        noinline fn textSearchFunction(ctx: *const Context, n: *const ast.Node) Error!V.Cell {
            if (n.func == .to_tsvector and n.integer & 6 != 0) return jsonToVector(ctx, n);
            const TS = Io.TextSearch;
            // One argument: default_text_search_config.
            const default_config = n.integer & 1 != 0;
            const config_cell = if (default_config) V.Cell{ .text = .{} } else try eval(ctx, n.b);
            const input = try eval(ctx, if (default_config) n.b else ctx.pool.nodes[n.b].next);
            if (config_cell == .null_value or input == .null_value) return .null_value;
            const text = input.text.slice();
            const ts_config = if (default_config) defaultTextSearch(ctx) else TS.configByName(config_cell.text.slice()) catch |err| {
                if (err != error.UndefinedObject) return err;
                // A configuration of the user's own (types lane round 5).
                var user: text_search_dict.UserConfig = undefined;
                if (!try userTextSearchConfig(ctx, config_cell.text.slice(), &user)) return err;
                var out: TS.Out = .{};
                switch (n.func) {
                    .to_tsvector => {
                        try TS.toVectorUser(text, &user, &out, ctx.session.control);
                        return .{ .tsvector = try Io.textIn(out.slice(), ctx.session) };
                    },
                    .to_tsquery => textSearchNotice(ctx, try TS.toQueryUser(text, .to, &user, &out), text),
                    .plainto_tsquery => textSearchNotice(ctx, try TS.toQueryUser(text, .plain, &user, &out), text),
                    else => textSearchNotice(ctx, try TS.toQueryUser(text, .phrase, &user, &out), text),
                }
                return .{ .tsquery = try Io.textIn(out.slice(), ctx.session) };
            };
            var out: TS.Out = .{};
            switch (n.func) {
                .to_tsvector => {
                    try TS.toVector(text, ts_config, &out, ctx.session.control);
                    return .{ .tsvector = try Io.textIn(out.slice(), ctx.session) };
                },
                .to_tsquery => textSearchNotice(ctx, try TS.toQuery(text, .to, ts_config, &out), text),
                .plainto_tsquery => textSearchNotice(ctx, try TS.toQuery(text, .plain, ts_config, &out), text),
                else => textSearchNotice(ctx, try TS.toQuery(text, .phrase, ts_config, &out), text),
            }
            return .{ .tsquery = try Io.textIn(out.slice(), ctx.session) };
        }

        /// parse_tsquery's nuisance NOTICEs (tsquery.c, tsquery_cleanup.c)
        /// for a query built from `text`, sent through the engine.
        pub fn textSearchNotice(ctx: *const Context, lexemes: Io.TextSearch.QueryLexemes, text: []const u8) void {
            if (ctx.planning) return;
            const hook = ctx.session.engine orelse return;
            var buffer: [1024]u8 = undefined;
            const message = switch (lexemes) {
                .some => return,
                .none => std.fmt.bufPrint(&buffer, "text-search query doesn't contain lexemes: \"{s}\"", .{text[0..@min(text.len, 960)]}) catch return,
                .stop_words => "text-search query contains only stop words or doesn't contain lexemes, ignored",
            };
            var empty: [0]u8 = undefined;
            _ = hook.call(hook.ptr, .notice, message, "", 0, 0, 0, &empty) catch {};
        }

        fn defaultTextSearch(ctx: *const Context) Io.TextSearch.Configuration {
            return if (ctx.session.text_search_config == 0) .simple else .english;
        }

        /// ts_match_tq / ts_match_tt: to_tsvector(text) @@ query, the query
        /// plainto_tsquery(text) for text @@ text (default configuration).
        fn textMatchText(ctx: *const Context, left: *const V.Cell, right: *const V.Cell, plain: bool) Error!bool {
            const TS = Io.TextSearch;
            const ts_config = defaultTextSearch(ctx);
            var vector: TS.Out = .{};
            try TS.toVector(left.text.slice(), ts_config, &vector, ctx.session.control);
            if (!plain) return TS.matches(vector.slice(), right.tsquery.slice(), ctx.session.control);
            var query: TS.Out = .{};
            _ = try TS.toQuery(right.text.slice(), .plain, ts_config, &query);
            return TS.matches(vector.slice(), query.slice(), ctx.session.control);
        }

        /// Compiles `pattern` (an ARE under `flags`) and searches `subject`;
        /// every text position of the simulation is a checkpoint.
        pub fn regexMatch(ctx: *const Context, subject: []const u8, pattern: []const u8, flags: regex.Flags) Error!bool {
            var program: regex.Matcher(config.regex_states, config.text_bytes) = .{};
            try program.compileReported(pattern, flags, config.expr_depth, ctx.session.report);
            return program.search(subject, ctx.session.control);
        }

        fn clockValue(ctx: *const Context, func: ast.Func, typmod: i32) Error!V.Cell {
            const session = ctx.session;
            const value: ?i64 = switch (func) {
                .now, .transaction_timestamp, .current_timestamp, .current_date, .localtime, .localtimestamp, .current_time => session.transaction_us,
                .statement_timestamp => session.statement_us,
                .clock_timestamp => if (session.clock) |clock| clock() else null,
                else => unreachable,
            };
            const us = value orelse return error.ClockUnavailable;
            if (func == .current_date) return .{ .date = temporal.timestampToDate(temporal.toLocal(&session.zone, us)) };
            // GetSQLLocalTime / GetSQLLocalTimestamp / GetSQLCurrentTime:
            // the transaction start in the session zone, rounded to p.
            const local = temporal.toLocal(&session.zone, us);
            switch (func) {
                .localtimestamp => return .{ .timestamp = temporal.roundTimestamp(local, typmod) },
                .localtime => return .{ .time = time_of_day.round(time_of_day.ofTimestamp(local), typmod) },
                .current_time => {
                    const east = @divFloor(local - us, temporal.usecs_per_second);
                    return .{ .timetz = .{ .us = time_of_day.round(time_of_day.ofTimestamp(local), typmod), .zone = @intCast(-east) } };
                },
                .current_timestamp => return .{ .timestamptz = temporal.roundTimestamp(us, typmod) },
                else => {},
            }
            return .{ .timestamptz = us };
        }

        /// The text a `->` / `->>` / `#>` on json extracted: inline when it
        /// fits a cell, else kept where it was written in the statement value
        /// region (out.wide).
        fn extractedJson(ctx: *const Context, out: *J.Buffer) Error!V.Text {
            const bytes = out.written();
            if (bytes.len <= config.text_bytes) {
                var value: V.Text = .{};
                @memcpy(value.bytes[0..bytes.len], bytes);
                value.len = bytes.len;
                return value;
            }
            if (out.wide.len == 0) return error.TextCapacity;
            if (bytes.len > Io.outOfLineLimit(ctx.session)) return error.ProgramLimitExceeded;
            const region = Io.spillRegion(ctx.session) orelse return error.TextCapacity;
            region.used += bytes.len;
            return V.Text.fromValueBytes(bytes);
        }

        fn jsonResult(ctx: *const Context, bytes: []const u8, at: ?usize, as_text: bool) Error!V.Cell {
            const position = at orelse return .null_value;
            if (as_text) {
                var text: V.Text = .{};
                var out: J.Text = .{ .bytes = &text.bytes };
                if (J.renderText(bytes, position, &out)) |present| {
                    if (!present) return .null_value;
                    text.len = out.len;
                    return .{ .text = text };
                } else |err| if (err != error.TextCapacity) return err;
                return jsonTextOutOfLine(ctx, bytes, position);
            }
            // A sub-document longer than a cell is out of line (value-heap lane).
            const size = @import("jsonb.sig").sizeAt(bytes, position);
            if (size > config.text_bytes) return .{ .jsonb = try Io.textIn(bytes[position..][0..size], ctx.session) };
            var text: V.Text = .{};
            text.len = J.copyValue(bytes, position, &text.bytes).len;
            return .{ .jsonb = text };
        }

        /// ->> / #>> text longer than a cell (value-heap lane).
        noinline fn jsonTextOutOfLine(ctx: *const Context, bytes: []const u8, position: usize) Error!V.Cell {
            const region = Io.spillRegion(ctx.session) orelse return error.TextCapacity;
            var out: J.Text = .{ .bytes = region.available() };
            const present = J.renderText(bytes, position, &out) catch |err| return if (err == error.TextCapacity) error.WorkspaceCapacity else err;
            if (!present) return .null_value;
            if (out.len > outOfLineLimit(ctx.session)) return error.ProgramLimitExceeded;
            if (out.len <= config.text_bytes) return textCell(out.bytes[0..out.len]);
            region.used += out.len;
            return .{ .text = V.Text.fromValueBytes(out.bytes[0..out.len]) };
        }

        // Keep the wide operator and function temporaries out of scalar reads.
        fn evalBinary(ctx: *const Context, n: *const ast.Node, id: u16) Error!V.Cell {
            return switch (n.op) {
                .add, .sub, .mul, .div, .mod => evalArithmetic(ctx, n),
                else => evalBinaryGeneral(ctx, n, id),
            };
        }

        fn evalArithmetic(ctx: *const Context, n: *const ast.Node) Error!V.Cell {
                    // Preserve left-to-right evaluation, including a right
                    // expression when the left is NULL. Borrow stable row
                    // columns instead of copying the full tagged payload.
                    var left_value: V.Cell = undefined;
                    var right_value: V.Cell = undefined;
                    const left = try evalRef(ctx, n.a, &left_value);
                    const right = try evalRef(ctx, n.b, &right_value);
                    if (left.* == .null_value or right.* == .null_value) return .null_value;
                    if (left.* == .integer and right.* == .integer and value_module.integral(n.ty))
                        return .{ .integer = arithmetic(n.op, n.ty, left.integer, right.integer) catch |err| return integerFailure(ctx, err, n.ty) };
                    if (n.ty == .interval and (n.op == .mul or n.op == .div)) {
                        const span = if (left.* == .interval) left.interval else right.interval;
                        const factor = if (left.* == .interval) right.float8 else left.float8;
                        return .{ .interval = if (n.op == .mul) try stats.intervalMultiply(span, factor) else try stats.intervalDivide(span, factor) };
                    }
                    return Io.arithmetic(n.op, left, right, n.ty, ctx.session);

        }

        /// int2/int4/int8 arithmetic overflow: `smallint out of range`
        /// and its kin (division by zero keeps its own message).
        noinline fn integerFailure(ctx: *const Context, err: Error, ty: ast.Type) Error {
            if (err != error.IntegerOverflow and err != error.NumericValueOutOfRange) return err;
            return Io.integerRangeFailure(ctx.session, err, ty);
        }

        fn evalBinaryGeneral(ctx: *const Context, n: *const ast.Node, id: u16) Error!V.Cell {
            switch (n.op) {
                .eq, .ne, .lt, .le, .gt, .ge, .is_distinct, .is_not_distinct, .contains, .contained, .exists, .overlap, .over_left, .over_right, .adjacent, .within_eq, .contains_eq, .same, .regex_match, .text_match => return boolCell(try truth(ctx, id)),
                .image_eq, .image_ne, .image_lt, .image_le, .image_gt, .image_ge, .pattern_lt, .pattern_le, .pattern_ge, .pattern_gt => return boolCell(try truth(ctx, id)),
                .distance => {
                    const left = try eval(ctx, n.a);
                    const right = try eval(ctx, n.b);
                    if (left == .null_value or right == .null_value) return .null_value;
                    return .{ .float8 = geometric.distance(left.point, right.point) };
                },
                .concat => {
                    const left = try eval(ctx, n.a);
                    const right = try eval(ctx, n.b);
                    if (types.isArray(n.ty)) {
                        // array_cat / array_append / array_prepend are not strict.
                        const left_array = types.isArray(node(ctx, n.a).ty);
                        const right_array = types.isArray(node(ctx, n.b).ty);
                        const kind: array_eval.ArrayEval(config, @This()).Concat = if (left_array and right_array) .cat else if (left_array) .append else .prepend;
                        return array_eval.ArrayEval(config, @This()).concat(kind, &left, &right, n.ty, ctx.session);
                    }
                    if (left == .null_value or right == .null_value) return .null_value;
                    if (n.ty == .tsvector) {
                        var out: Io.TextSearch.Out = .{};
                        try Io.TextSearch.concatVectors(left.tsvector.slice(), right.tsvector.slice(), &out);
                        return .{ .tsvector = try Io.textIn(out.slice(), ctx.session) };
                    }
                    if (n.ty == .jsonb) {
                        var out: J.Buffer = .{};
                        try J.concatControlled(left.jsonb.slice(), right.jsonb.slice(), &out, ctx.session.control);
                        var value: V.Text = .{};
                        @memcpy(value.bytes[0..out.len], out.bytes[0..out.len]);
                        value.len = out.len;
                        return .{ .jsonb = value };
                    }
                    if (n.ty == .bytea) {
                        if (left.bytea.len + right.bytea.len > config.text_bytes) return concatOutOfLine(ctx, &left, &right, true);
                        var bytes: V.Text = .{};
                        bytes.len = try bytea_module.concat(left.bytea.slice(), right.bytea.slice(), &bytes.bytes);
                        return .{ .bytea = bytes };
                    }
                    if (V.outOfLine(&left) != null or V.outOfLine(&right) != null) return concatOutOfLine(ctx, &left, &right, false);
                    var text: V.Text = .{};
                    // anytextcat/textanycat cast booleans to 'true'/'false' (measured on PG18).
                    appendCell(&text, &left, true, ctx.session) catch |err| return if (err == error.TextCapacity) concatOutOfLine(ctx, &left, &right, false) else err;
                    appendCell(&text, &right, true, ctx.session) catch |err| return if (err == error.TextCapacity) concatOutOfLine(ctx, &left, &right, false) else err;
                    return .{ .text = text };
                },
                .bit_and, .bit_or, .bit_xor, .shift_left, .shift_right => {
                    // Range << and >> are boolean predicates.
                    if (n.ty == .boolean) return boolCell(try truth(ctx, id));
                    const left = try eval(ctx, n.a);
                    const right = try eval(ctx, n.b);
                    if (left == .null_value or right == .null_value) return .null_value;
                    return .{ .integer = bitwise(n.op, n.ty, left.integer, right.integer) };
                },
                .add, .sub, .mul, .div, .mod => unreachable,
                .arrow, .arrow_text => {
                    const left = try eval(ctx, n.a);
                    const right = try eval(ctx, n.b);
                    if (left == .null_value or right == .null_value) return .null_value;
                    if (node(ctx, n.a).ty == .json) {
                        var out: J.Buffer = .{};
                        if (Io.spillRegion(ctx.session)) |region| out.wide = region.available();
                        const selector: J.JsonSelector = if (right == .integer) .{ .index = right.integer } else .{ .field = right.text.slice() };
                        if (!(J.extractJsonControlled(left.text.slice(), selector, n.op == .arrow_text, &out, ctx.session.control) catch |err| return Io.jsonOperandFailure(ctx.session, err, left.text.slice()))) return .null_value;
                        return .{ .text = try extractedJson(ctx, &out) };
                    }
                    const bytes = left.jsonb.slice();
                    const at = if (right == .integer) J.element(bytes, right.integer) else J.field(bytes, right.text.slice());
                    return jsonResult(ctx, bytes, at, n.op == .arrow_text);
                },
                .path, .path_text => {
                    const left = try eval(ctx, n.a);
                    const right = try eval(ctx, n.b);
                    if (left == .null_value or right == .null_value) return .null_value;
                    if (node(ctx, n.a).ty == .json) {
                        var out: J.Buffer = .{};
                        if (Io.spillRegion(ctx.session)) |region| out.wide = region.available();
                        if (!(J.extractJsonControlled(left.text.slice(), .{ .path = right.text.slice() }, n.op == .path_text, &out, ctx.session.control) catch |err| return Io.jsonOperandFailure(ctx.session, err, left.text.slice()))) return .null_value;
                        return .{ .text = try extractedJson(ctx, &out) };
                    }
                    const bytes = left.jsonb.slice();
                    return jsonResult(ctx, bytes, try J.path(bytes, right.text.slice()), n.op == .path_text);
                },
                else => unreachable,
            }
        }

        /// pg_get_expr: pg_node_tree values reference their definition; the
        /// engine deparses it (B11 wave 6, catalog lane). Plain text is
        /// returned, or deparsed again when pretty. noinline keeps its text
        /// buffer out of catalogValue's frame.
        noinline fn nodeTreeExpression(ctx: *const Context, n: *const ast.Node, first: V.Cell) Error!V.Cell {
            const second = node(ctx, n.b).next;
            const third = if (second == none) none else node(ctx, second).next;
            var pretty = false;
            if (third != none) {
                const flag = try eval(ctx, third);
                if (flag == .null_value) return .null_value;
                pretty = flag.boolean;
            }
            const relation = try eval(ctx, second);
            if (relation == .null_value) return .null_value;
            const hook = ctx.session.sequences orelse return first;
            const render = hook.expression_text orelse return first;
            const target: u32 = @intCast(relation.integer & 0xffff_ffff);
            const text = first.text.slice();
            var buffer: [config.text_bytes]u8 = undefined;
            const length = (render(hook.ptr, target, text, pretty, &buffer) catch |err| {
                if (err != error.TextCapacity) return err;
                const region = ctx.session.value_bytes orelse return err;
                const available = region.hold();
                var written: usize = 0;
                defer region.settle(available, written);
                written = (render(hook.ptr, target, text, pretty, available) catch |wide_err|
                    return if (wide_err == error.TextCapacity) error.WorkspaceCapacity else wide_err) orelse return first;
                return .{ .text = V.Text.fromValueBytes(available[0..written]) };
            }) orelse return first;
            return textCell(buffer[0..length]);
        }

        /// `||` whose result outgrows a cell (value-heap lane): the text
        /// outputs (or bytea bytes) of both operands, out of line in the
        /// statement value region.
        noinline fn concatOutOfLine(ctx: *const Context, left: *const V.Cell, right: *const V.Cell, bytes: bool) Error!V.Cell {
            const region = Io.spillRegion(ctx.session) orelse return error.TextCapacity;
            const available = region.available();
            var used: usize = 0;
            // Operand bytes live below the region's used mark: never in `available`.
            for ([_]*const V.Cell{ left, right }) |cell| {
                if (bytes) {
                    const part = cell.bytea.slice();
                    if (part.len > available.len - used) return error.WorkspaceCapacity;
                    @memcpy(available[used..][0..part.len], part);
                    used += part.len;
                } else {
                    const part = Io.format(cell, true, ctx.session, available[used..]) catch |err| return if (err == error.TextCapacity) error.WorkspaceCapacity else err;
                    used += part.len;
                }
            }
            if (used > outOfLineLimit(ctx.session)) return error.ProgramLimitExceeded;
            if (used <= config.text_bytes) {
                var text: V.Text = .{ .len = used };
                @memcpy(text.bytes[0..used], available[0..used]);
                return if (bytes) .{ .bytea = text } else .{ .text = text };
            }
            region.used += used;
            const text = V.Text.fromValueBytes(available[0..used]);
            return if (bytes) .{ .bytea = text } else .{ .text = text };
        }

        /// The longest out-of-line value a statement may build.
        fn outOfLineLimit(session: *const Session) usize {
            if (session.max_value_bytes == 0) return config.max_value_bytes;
            return @min(config.max_value_bytes, session.max_value_bytes);
        }

        /// to_tsvector(json | jsonb) and json[b]_to_tsvector (binder
        /// jsonTextSearch flags in `integer`).
        noinline fn jsonToVector(ctx: *const Context, n: *const ast.Node) Error!V.Cell {
            const TS = Io.TextSearch;
            const JT = @import("json_tsvector.sig");
            const W = JT.Walk(TS, config.numeric_digits, config.expr_depth);
            const default_config = n.integer & 1 != 0;
            var item = n.b;
            const config_cell = if (default_config) V.Cell{ .text = .{} } else blk: {
                const cell = try eval(ctx, item);
                item = node(ctx, item).next;
                break :blk cell;
            };
            const document = try eval(ctx, item);
            const flags_id = node(ctx, item).next;
            const flags_cell: V.Cell = if (flags_id == none) .null_value else try eval(ctx, flags_id);
            if (config_cell == .null_value or document == .null_value or (flags_id != none and flags_cell == .null_value)) return .null_value;
            const ts_config = if (default_config) defaultTextSearch(ctx) else try TS.configByName(config_cell.text.slice());
            const flags = if (flags_id == none) JT.string else try JT.parseFlags(flags_cell.jsonb.slice(), ctx.session.report);
            var vector: TS.Vector = .{};
            var state: W.State = .{ .vector = &vector, .config = ts_config, .control = ctx.session.control, .flags = flags };
            if (n.integer & 8 != 0) try W.jsonbValues(&state, document.jsonb.slice(), 0, 0) else try W.jsonValues(&state, document.text.slice());
            var out: TS.Out = .{};
            try TS.finishVector(&vector, &out);
            return .{ .tsvector = (try textCell(out.slice())).text };
        }

        /// to_char for timestamps, intervals and numbers (formatting.sig);
        /// a result longer than a cell is out of line (Io.Growing).
        noinline fn toChar(ctx: *const Context, n: *const ast.Node) Error!V.Cell {
            const argument = try eval(ctx, n.b);
            const format = try eval(ctx, node(ctx, n.b).next);
            if (argument == .null_value or format == .null_value) return .null_value;
            const template = format.text.slice();
            const report = ctx.session.report;
            const control = ctx.session.control;
            var tm: formatting.Tm = undefined;
            var interval = false;
            var zone_name: tzif.Name = .{};
            switch (argument) {
                .timestamp, .timestamptz => |us| {
                    if (template.len == 0 or !temporal.finiteTimestamp(us)) return .null_value;
                    if (argument == .timestamptz) {
                        temporal.zoneAbbrev(&ctx.session.zone, us, &zone_name);
                        const offset = temporal.offsetAt(&ctx.session.zone, us);
                        tm = formatting.timestampTm(us + @as(i64, offset) * temporal.usecs_per_second, offset, zone_name.slice());
                    } else tm = formatting.timestampTm(us, 0, null);
                },
                .interval => |value| {
                    if (template.len == 0 or !temporal.finiteInterval(value)) return .null_value;
                    tm = formatting.intervalTm(value);
                    interval = true;
                },
                else => {},
            }
            var result: Io.Growing = undefined;
            result.init(ctx.session);
            const out = result.out.bytes[result.out.len..];
            const written = switch (argument) {
                .timestamp, .timestamptz, .interval => formatting.toChar(&tm, interval, template, out, report, control),
                .integer => |value| formatting.intToChar(value, node(ctx, n.b).ty == .int8, template, out, report, control),
                .float4 => |value| formatting.floatToChar(value, true, template, out, report, control),
                .float8 => |value| formatting.floatToChar(value, false, template, out, report, control),
                .numeric => |*value| blk: {
                    var digits: [2048]u8 = undefined;
                    const length = Io.Numerics.formatLength(value);
                    if (length <= digits.len) {
                        const text = Io.Numerics.format(value, &digits) catch |err| break :blk err;
                        break :blk formatting.numericToChar(text, template, out, report, control);
                    }
                    // A long value's numeric_out text (up to 147457 bytes)
                    // sits at the end of the output space and the result is
                    // written in front of it.
                    if (length >= out.len) break :blk error.TextCapacity;
                    const text = Io.Numerics.format(value, out[out.len - length ..]) catch |err| break :blk err;
                    break :blk formatting.numericToChar(text, template, out[0 .. out.len - length], report, control);
                },
                else => return error.UndefinedFunction,
            } catch |err| {
                if (err == error.TextCapacity) result.out.full = true;
                return result.failure(err);
            };
            result.out.len += written;
            return .{ .text = try result.finish(ctx.session) };
        }

        /// json_build_object / json_build_array (json: `{"k" : v, ...}`,
        /// `[v, ...]`) and their jsonb forms. NULL values are JSON null;
        /// a NULL key is 22004.
        noinline fn jsonBuild(ctx: *const Context, n: *const ast.Node) Error!V.Cell {
            const object = n.func == .json_build_object or n.func == .jsonb_build_object;
            const jsonb_result = n.func == .jsonb_build_object or n.func == .jsonb_build_array;
            // VARIADIC array: its elements are the arguments; NULL is NULL.
            var spread: V.Cell = .null_value;
            if (n.integer & functions_builtin.variadic_flag != 0) {
                spread = try eval(ctx, n.b);
                if (spread == .null_value) return .null_value;
                if (object and V.Arrays.shape(spread.array.slice()).count() % 2 != 0) return buildArgumentsOdd(ctx, n);
            }
            // A result longer than a cell is out of line (Io.Growing).
            var result: Io.Growing = undefined;
            result.init(ctx.session);
            var evaluating = false;
            jsonBuildInto(ctx, n, object, jsonb_result, &spread, &result, &evaluating) catch |err| {
                if (evaluating) {
                    result.discard();
                    return err;
                }
                return result.failure(err);
            };
            if (jsonb_result) return result.finishJsonb(ctx.session);
            return .{ .text = try result.finish(ctx.session) };
        }

        fn buildArgumentsOdd(ctx: *const Context, n: *const ast.Node) Error {
            if (ctx.session.report) |report| _ = report.begin(error.InvalidParameterValue).message("argument list must have even number of elements", .{})
                .hint("The arguments of {s}() must consist of alternating keys and values.", .{@tagName(n.func)});
            return error.InvalidParameterValue;
        }

        fn jsonBuildInto(ctx: *const Context, n: *const ast.Node, object: bool, jsonb_result: bool, spread: *const V.Cell, result: *Io.Growing, evaluating: *bool) Error!void {
            const out = &result.out;
            try out.byte(if (object) '{' else '[');
            if (spread.* != .null_value) {
                const element = types.elementType(node(ctx, n.b).ty) orelse return error.UndefinedFunction;
                var reader = V.Arrays.Reader.init(spread.array.slice());
                var cell: V.Cell = .null_value;
                var position: usize = 0;
                while (reader.next(&cell)) : (position += 1) try jsonBuildItem(ctx, out, &cell, element, object, jsonb_result, position);
            } else {
                var item = n.b;
                var position: usize = 0;
                while (item != none) : ({
                    item = node(ctx, item).next;
                    position += 1;
                }) {
                    result.hold();
                    evaluating.* = true;
                    const cell = try eval(ctx, item);
                    evaluating.* = false;
                    try result.rejoin();
                    try jsonBuildItem(ctx, out, &cell, node(ctx, item).ty, object, jsonb_result, position);
                }
            }
            try out.byte(if (object) '}' else ']');
        }

        /// One json[b]_build_object / _array argument (json.c
        /// json_build_object_worker, jsonb.c jsonb_build_object_worker).
        fn jsonBuildItem(ctx: *const Context, out: anytype, cell: *const V.Cell, ty: ast.Type, object: bool, jsonb_result: bool, position: usize) Error!void {
            const JB = @import("json_build.sig").JsonBuild(config);
            const key = object and position % 2 == 0;
            if (position != 0) try out.append(if (object and !key) " : " else ", ");
            if (key and cell.* == .null_value) {
                if (jsonb_result) {
                    if (ctx.session.report) |report| _ = report.begin(error.InvalidParameterValue).message("argument {d}: key must not be null", .{position + 1});
                    return error.InvalidParameterValue;
                }
                if (ctx.session.report) |report| _ = report.begin(error.NullValueNotAllowed).message("null value not allowed for object key", .{});
                return error.NullValueNotAllowed;
            }
            JB.append(out, cell, ty, key, jsonb_result, ctx.session) catch |err| {
                if (key and err == error.InvalidParameterValue) {
                    if (ctx.session.report) |report| _ = report.begin(err).message("key value must be scalar, not array, composite, or json", .{});
                }
                return err;
            };
        }

        fn functionCatalogValue(ctx: *const Context, n: *const ast.Node) Error!V.Cell {
            const first = try eval(ctx, n.b);
            if (first == .null_value) return .null_value;
            const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
            const get_text = hook.catalog_text orelse return error.UnsupportedStatement;
            const kind: value_module.CatalogText = switch (n.func) {
                .pg_get_function_arguments => .function_arguments,
                .pg_get_function_identity_arguments => .function_identity_arguments,
                .pg_get_function_result => .function_result,
                .pg_get_functiondef => .function_definition,
                .pg_get_function_arg_default => .function_arg_default,
                else => .function_sqlbody,
            };
            // pg_get_function_arg_default's argument number.
            var sub: i32 = 0;
            if (n.func == .pg_get_function_arg_default) {
                const second = try eval(ctx, node(ctx, n.b).next);
                if (second == .null_value) return .null_value;
                sub = @import("std").math.cast(i32, second.integer) orelse return .null_value;
            }
            const oid = @import("std").math.cast(u32, first.integer) orelse return error.NumericValueOutOfRange;
            var buffer: [config.text_bytes]u8 = undefined;
            const used = (get_text(hook.ptr, kind, oid, 0, sub, &buffer) catch |err| {
                // A definition wider than a cell goes to the value region.
                if (err != error.TextCapacity) return err;
                const region = ctx.session.value_bytes orelse return err;
                const available = region.hold();
                var written: usize = 0;
                defer region.settle(available, written);
                written = (get_text(hook.ptr, kind, oid, 0, sub, available) catch |wide_err|
                    return if (wide_err == error.TextCapacity) error.WorkspaceCapacity else wide_err) orelse return .null_value;
                return .{ .text = V.Text.fromValueBytes(available[0..written]) };
            }) orelse return .null_value;
            return textCell(buffer[0..used]);
        }

        fn evalLargeObjectFile(ctx: *const Context, n: *const ast.Node) Error!V.Cell {
            const hooks = ctx.session.sequences orelse return error.UnsupportedStatement;
            const transfer = hooks.large_object_file orelse return error.UnsupportedStatement;
            const next = node(ctx, n.b).next;
            const function: u32 = if (n.func == .lo_export) 765 else if (next == ast.none) 764 else 767;
            try transfer.authorize(hooks.ptr, function);
            const first = try eval(ctx, n.b);
            if (first == .null_value) return .null_value;
            if (n.func == .lo_import and next == ast.none)
                return .{ .integer = try transfer.call(hooks.ptr, .import_file, 0, first.text.slice()) };
            const second = try eval(ctx, next);
            if (second == .null_value) return .null_value;
            const oid = @import("std").math.cast(u32, if (n.func == .lo_import) second.integer else first.integer) orelse
                return error.NumericValueOutOfRange;
            return .{ .integer = if (n.func == .lo_import)
                try transfer.call(hooks.ptr, .import_file, oid, first.text.slice())
            else
                try transfer.call(hooks.ptr, .export_file, oid, second.text.slice()) };
        }

        /// PreventCommandIfReadOnly's message naming the large-object
        /// function (`lo_open(INV_WRITE)` for a write open).
        noinline fn readOnlyCall(ctx: *const Context, err: Error, n: *const ast.Node) Error {
            if (err != error.ReadOnlyTransaction) return err;
            const report = ctx.session.report orelse return err;
            // The database hook cannot tell lo_creat from lo_create or
            // lo_truncate64 from lo_truncate: the SQL name is known here.
            if (report.active and report.err == err and n.func != .lo_creat and n.func != .lo_truncate64) return err;
            const name: []const u8 = if (n.func == .lo_open) "lo_open(INV_WRITE)" else @tagName(n.func);
            _ = report.begin(err).message("cannot execute {s}{s} in a read-only transaction", .{ name, if (n.func == .lo_open) "" else "()" });
            return err;
        }

        /// lo_open ... lo_put through the database's descriptor hook.
        fn evalLargeObjectDescriptor(ctx: *const Context, n: *const ast.Node) Error!V.Cell {
            var numbers: [3]i64 = .{ 0, 0, 0 };
            var bytes: []const u8 = &.{};
            var count: usize = 0;
            var item = n.b;
            while (item != ast.none) : (item = node(ctx, item).next) {
                const value = try eval(ctx, item);
                if (value == .null_value) return .null_value;
                if (value == .bytea) {
                    bytes = value.bytea.slice();
                } else if (count < numbers.len) numbers[count] = value.integer;
                count += 1;
            }
            const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
            const call = hook.large_object_function orelse return error.UnsupportedStatement;
            const function: u32 = switch (n.func) {
                .lo_open => 952, .lo_close => 953, .loread => 954, .lowrite => 955, .lo_lseek => 956,
                .lo_tell => 958, .lo_lseek64 => 3170, .lo_tell64 => 3171, else => 3460,
            };
            if (n.func == .loread) {
                var result: V.Cell = .{ .bytea = .{} };
                result.bytea.len = @intCast(try call(hook.ptr, function, numbers, bytes, &result.bytea.bytes));
                return result;
            }
            const value = try call(hook.ptr, function, numbers, bytes, &.{});
            if (n.func == .lo_put) return .null_value;
            return .{ .integer = value };
        }

        fn evalLargeObject(ctx: *const Context, n: *const ast.Node) Error!V.Cell {
            switch (n.func) {
                .lo_truncate, .lo_truncate64 => {
                    const descriptor = try eval(ctx, n.b);
                    const length = try eval(ctx, node(ctx, n.b).next);
                    if (descriptor == .null_value or length == .null_value) return .null_value;
                    const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
                    const call = hook.large_object_function orelse return error.UnsupportedStatement;
                    const function: u32 = if (n.func == .lo_truncate) 1004 else 3172;
                    const numbers: [3]i64 = .{ descriptor.integer, length.integer, 0 };
                    var empty: [0]u8 = .{};
                    return .{ .integer = try call(hook.ptr, function, numbers, empty[0..], empty[0..]) };
                },
                .lo_from_bytea, .lo_get => {
                    const a = try eval(ctx, n.b);
                    if (a == .null_value) return .null_value;
                    const oid = @import("std").math.cast(u32, a.integer) orelse return error.NumericValueOutOfRange;
                    const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
                    const call = hook.large_object_data orelse return error.UnsupportedStatement;
                    const b = node(ctx, n.b).next;
                    if (n.func == .lo_from_bytea) {
                        const data = try eval(ctx, b);
                        if (data == .null_value) return .null_value;
                        return .{ .integer = @intCast(try call(hook.ptr, .create, oid, 0, data.bytea.slice(), &.{}, null)) };
                    }
                    var offset: i64 = 0;
                    var requested: ?usize = null;
                    if (b != ast.none) {
                        const start = try eval(ctx, b);
                        const length = try eval(ctx, node(ctx, b).next);
                        if (start == .null_value or length == .null_value) return .null_value;
                        offset = start.integer;
                        if (length.integer < 0) return error.InvalidParameterValue;
                        requested = @intCast(length.integer);
                    }
                    // A large object longer than a cell is out of line
                    // (Io.Growing): lo_from_bytea(0, lo_get(loid)).
                    var result: Io.Growing = undefined;
                    result.init(ctx.session);
                    result.out.len = call(hook.ptr, .read, oid, offset, &.{}, result.out.bytes, requested) catch |err| {
                        // No room left: inline a full cell, else a full region.
                        if (err == error.TextCapacity) result.out.full = true;
                        return result.failure(err);
                    };

                    return .{ .bytea = try result.finish(ctx.session) };

                },
                .lo_create, .lo_creat, .lo_unlink => {
                    const arg = try eval(ctx, n.b);
                    if (arg == .null_value) return .null_value;
                    const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
                    const call = hook.large_object orelse return error.UnsupportedStatement;
                    const oid = if (n.func == .lo_creat) 0 else @import("std").math.cast(u32, arg.integer) orelse return error.NumericValueOutOfRange;
                    return .{ .integer = try call(hook.ptr, n.func != .lo_unlink, oid) };
                },
                else => unreachable,
            }
        }

        fn evalFunction(ctx: *const Context, n: *const ast.Node) Error!V.Cell {
            switch (n.func) {
                .mysql_date_add => return mysqlDateAdd(ctx, n),
                .mysql_last_insert_id => return .{ .numeric = Io.Numerics.fromInt(@intCast(ctx.session.mysql_last_insert_id)) },
                .grouping => {
                    // An enclosing block's GROUPING reads its grouped row's mask.
                    var owner=ctx;
                    for(0..n.level) |_| owner=owner.outer orelse return error.InternalError;
                    var value:i64=0;var item=n.b;
                    while(item!=none):(item=node(ctx,item).next) {
                        const shift:u6=@intCast(n.integer-1-node(ctx,item).integer);
                        value=value*2+@as(i64,@intCast((owner.grouping_mask>>shift)&1));
                    }
                    return .{.integer=value};
                },
                .window_call => unreachable,
                .greatest, .least => {
                    var best: V.Cell = .null_value;
                    var item = n.b;
                    while (item != none) : (item = node(ctx, item).next) {
                        const candidate = try eval(ctx, item);
                        if (candidate == .null_value) continue;
                        if (best == .null_value) { best = candidate; continue; }
                        if (n.input_ctype == .indeterminate) return indeterminateCollation(ctx, "string comparison");
                        const order = V.compare(&candidate, &best);
                        if ((n.func == .greatest and order > 0) or (n.func == .least and order < 0)) best = candidate;
                    }
                    return best;
                },
                .to_char => return toChar(ctx, n),
                .abs, .ceil, .floor, .trunc, .sign, .sqrt => {
                    if(n.planned_null) return .null_value;
                    const argument=try eval(ctx,n.b);
                    const scale_id=node(ctx,n.b).next;
                    const scale:V.Cell=if(scale_id==none) .{.integer=0} else try eval(ctx,scale_id);
                    if(argument==.null_value or scale==.null_value) return .null_value;
                    if(n.ty==.numeric) return .{.numeric=switch(n.func){
                        .abs=>Io.Numerics.absolute(&argument.numeric),.sign=>Io.Numerics.signum(&argument.numeric),
                        .sqrt=>Io.Numerics.sqrtIn(&argument.numeric,Io.spillRegion(ctx.session)) catch |err| return negativeRoot(ctx, err),
                        .ceil,.floor=>try Io.Numerics.directedIntegerIn(&argument.numeric,n.func==.ceil,Io.spillRegion(ctx.session)),
                        .trunc=>try Io.Numerics.truncIn(&argument.numeric,@intCast(scale.integer),Io.spillRegion(ctx.session)),else=>unreachable}};
                    if(n.ty==.float4) return .{.float4=@abs(argument.float4)};
                    if(n.ty==.float8) return .{.float8=switch(n.func){
                        .sqrt=>blk:{if(argument.float8<0) return negativeRoot(ctx, error.InvalidArgumentForPowerFunction);break :blk @sqrt(argument.float8);},
                        .abs=>@abs(argument.float8),.ceil=>@ceil(argument.float8),.floor=>@floor(argument.float8),.trunc=>@trunc(argument.float8),
                        .sign=>if(argument.float8>0) @as(f64,1) else if(argument.float8<0) -1 else 0,else=>unreachable}};
                    if(argument.integer==(-0x7fffffffffffffff-1)) return integerFailure(ctx, error.IntegerOverflow, n.ty);
                    return .{.integer=checkRange(if(argument.integer<0) -argument.integer else argument.integer,n.ty) catch |err| return integerFailure(ctx, err, n.ty)};
                },
                .round => {
                    const argument = try eval(ctx, n.b);
                    const scale_id = node(ctx, n.b).next;
                    const scale: V.Cell = if (scale_id == none) .{ .integer = 0 } else try eval(ctx, scale_id);
                    if (argument == .null_value or scale == .null_value) return .null_value;
                    if (n.ty == .float8) return .{ .float8 = float_text.rint(argument.float8) };
                    return .{ .numeric = Io.Numerics.roundIn(&argument.numeric, @intCast(scale.integer), Io.spillRegion(ctx.session)) catch |err| {
                        // round_var carried past the largest weight (make_result).
                        if (err == error.NumericValueOutOfRange) if (ctx.session.report) |report| {
                            _ = report.begin(err).message("value overflows numeric format", .{});
                        };
                        return err;
                    } };
                },
                .now, .transaction_timestamp, .statement_timestamp, .clock_timestamp, .current_timestamp, .current_date, .localtime, .localtimestamp, .current_time => return clockValue(ctx, n.func, n.typmod),
                .jsonb_typeof, .jsonb_array_length => {
                    const argument = try eval(ctx, n.b);
                    if (argument == .null_value) return .null_value;
                    const bytes = argument.jsonb.slice();
                    if (n.func == .jsonb_array_length) return .{ .integer = J.arrayLength(bytes) catch |err| {
                        const scalar = bytes[0] != @intFromEnum(@import("jsonb.sig").Tag.object);
                        if (ctx.session.report) |report| _ = report.begin(err).message("cannot get array length of a {s}", .{if (scalar) "scalar" else "non-array"});
                        return err;
                    } };
                    var text: V.Text = .{};
                    const name = J.typeName(bytes);
                    @memcpy(text.bytes[0..name.len], name);
                    text.len = name.len;
                    return .{ .text = text };
                },
                .nextval, .currval, .setval, .lastval, .identity_next => return sequenceValue(ctx, n),
                .lo_truncate, .lo_truncate64, .lo_from_bytea, .lo_get, .lo_create, .lo_creat, .lo_unlink, .lo_import, .lo_export => unreachable,
                .lo_open, .lo_close, .loread, .lowrite, .lo_lseek, .lo_lseek64, .lo_tell, .lo_tell64, .lo_put => unreachable,
                .current_database, .current_schema, .current_schemas, .version, .pg_encoding_to_char, .to_regtype, .to_regclass, .to_regproc, .format_type, .pg_get_expr, .regclass_in, .regtype_in, .regclass_out, .regtype_out,
                .to_regnamespace, .regnamespace_in, .regnamespace_out, .to_regprocedure, .regprocedure_in, .regprocedure_out, .to_regrole, .regrole_in, .regrole_out,
                .to_regoper, .to_regoperator, .to_regcollation, .to_regtypemod, .regx_in, .regx_out,
                .acldefault, .pg_get_userbyid, .pg_tablespace_location, .pg_table_is_visible, .pg_function_is_visible, .pg_type_is_visible, .pg_get_indexdef, .pg_get_constraintdef, .pg_get_triggerdef, .pg_get_ruledef, .pg_get_viewdef, .pg_get_statisticsobjdef_columns, .pg_relation_is_publishable, .pg_get_partkeydef, .pg_partition_root, .pg_get_partition_constraintdef => return catalogValue(ctx, n),
                .satisfies_hash_partition => return satisfiesHashPartition(ctx, n),
                .pg_get_function_arguments, .pg_get_function_identity_arguments, .pg_get_function_result, .pg_get_function_sqlbody, .pg_get_functiondef, .pg_get_function_arg_default => return functionCatalogValue(ctx, n),
                .pg_partition_ancestors, .array_subquery, .json_array_subquery => return error.UnsupportedStatement,
                .obj_description, .col_description, .shobj_description, .current_user, .session_user, .system_user => return objectText(ctx, n),
                .has_table_privilege, .has_column_privilege, .has_any_column_privilege, .has_schema_privilege,
                .has_sequence_privilege, .has_type_privilege, .pg_has_role, .has_database_privilege, .has_function_privilege,
                .has_language_privilege, .has_foreign_data_wrapper_privilege, .has_server_privilege, .has_tablespace_privilege,
                .has_parameter_privilege, .has_largeobject_privilege, .row_security_active => return privilegeInquiry(ctx, n),
                .makeaclitem => return makeAclItem(ctx, n),
                // Its text search configuration and output buffers are large:
                // kept out of evalFunction's frame, which nested calls
                // (abs(abs(...))) stack once per level.
                .to_tsvector, .to_tsquery, .plainto_tsquery, .phraseto_tsquery => return textSearchFunction(ctx, n),
                .regexp_like => {
                    const subject = try eval(ctx, n.b);
                    const pattern = try eval(ctx, ctx.pool.nodes[n.b].next);
                    const options_id = ctx.pool.nodes[ctx.pool.nodes[n.b].next].next;
                    const options = if (options_id != none) try eval(ctx, options_id) else V.Cell{ .text = .{} };
                    if (subject == .null_value or pattern == .null_value or options == .null_value) return .null_value;
                    if (n.input_ctype == .indeterminate) return error.IndeterminateCollation;
                    const parsed = try regex.parseOptionsReported(options.text.slice(), .{ .ascii = n.input_ctype == .c, .unicode = n.input_ctype == .unicode_fast }, "regexp_like()", ctx.session.report);

                    return .{ .boolean = try regexMatch(ctx, subject.text.slice(), pattern.text.slice(), parsed.flags) };
                },
                .similar_to_escape => {
                    const pattern = try eval(ctx, n.b);
                    const escape_id = ctx.pool.nodes[n.b].next;
                    const escape = if (escape_id != none) try eval(ctx, escape_id) else V.Cell.null_value;
                    if (pattern == .null_value or (escape_id != none and escape == .null_value)) return .null_value;
                    var converted: [3 * config.text_bytes + 23]u8 = undefined;
                    return textCell(try regex.similarToRegexReported(pattern.text.slice(), if (escape_id == none) null else escape.text.slice(), &converted, ctx.session.report));
                },
                .enum_first, .enum_last, .enum_range => return enumFunction(ctx, n),
                .pg_typeof => {
                    // The argument is evaluated (its errors surface); its
                    // bound type is the result.
                    _ = try eval(ctx, n.b);
                    return .{ .regtype = @intCast(n.integer) };
                },
                .pg_collation_for => {
                    // Not strict: the argument is evaluated, then its type
                    // must have collations (42804); no collation is NULL.
                    _ = try eval(ctx, n.b);
                    if (n.integer < 0) {
                        const ty = ctx.pool.nodes[n.b].ty;
                        if (ctx.session.report) |report| _ = report.begin(error.TypeMismatch).message("collations are not supported by type {s}", .{types.sqlTypeName(types.dataTypeOf(ty))});
                        return error.TypeMismatch;
                    }
                    if (n.integer == 0) return .null_value;
                    var buffer: [2 * 64 + 4 + 2 * 64]u8 = undefined;
                    const hook = ctx.session.engine orelse return error.UnsupportedStatement;
                    const reply = try hook.call(hook.ptr, .collation_name, "", "", n.integer, 0, 0, &buffer);
                    if (reply.null_value) return .null_value;
                    return textCell(buffer[0..reply.len]);
                },
                .pg_get_serial_sequence => {
                    const table = try eval(ctx, n.b);
                    const column = try eval(ctx, ctx.pool.nodes[n.b].next);
                    if (table == .null_value or column == .null_value) return .null_value;
                    const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
                    const lookup = hook.serial_sequence orelse return error.UnsupportedStatement;
                    var buffer: [value_module.serial_name_bytes]u8 = undefined;
                    const length = (try lookup(hook.ptr, table.text.slice(), column.text.slice(), &buffer)) orelse return .null_value;
                    return textCell(buffer[0..length]);
                },
                .lower, .upper, .initcap, .casefold, .char_length, .octet_length, .bit_length, .substring, .btrim, .ltrim, .rtrim, .strpos, .replace,
                .left, .right, .repeat, .reverse, .lpad, .rpad, .split_part, .starts_with, .ascii, .chr, .translate, .concat, .concat_ws, .quote_ident, .quote_literal,
                .overlay, .to_hex => return builtins.Builtins(config, @This()).call(ctx, n),
                .power, .ln, .log, .log10, .exp, .mod, .div, .pi, .degrees, .radians, .cbrt, .sin, .cos, .sind, .cosd, .tan, .cot, .asin, .acos, .atan, .atan2, .gcd, .lcm, .scale, .min_scale, .trim_scale,
                .width_bucket, .sinh, .cosh, .tanh, .asinh, .acosh, .atanh, .tand, .cotd, .asind, .acosd, .atand, .atan2d, .factorial => return builtins.Builtins(config, @This()).call(ctx, n),
                .extract, .extract_tz, .date_part, .date_part_tz, .date_trunc, .date_trunc_tz, .date_bin, .age, .age_tz, .justify_days, .justify_hours, .justify_interval, .make_date, .make_time, .make_timestamp, .make_timestamptz, .date_add, .date_subtract, .isfinite => return builtins.Builtins(config, @This()).call(ctx, n),
                .tds_dateadd => {
                    const number = try eval(ctx, n.b);
                    const date = try eval(ctx, node(ctx, n.b).next);
                    if (number == .null_value or date == .null_value) return .null_value;
                    const amount = number.integer;
                    if (amount < -2147483648 or amount > 2147483647) return error.IntegerOverflow;
                    const first = temporal.dateOf(1, 1, 1);
                    const last = temporal.dateOf(9999, 12, 31);
                    if (date.date < first or date.date > last) return error.DatetimeFieldOverflow;
                    const part: ast.DateAddPart = @enumFromInt(n.integer);
                    const result = switch (part) {
                        .days, .weeks => try temporal.datePlusDays(date.date, amount * (if (part == .weeks) @as(i64, 7) else 1)),
                        .months, .quarters, .years => blk: {
                            const months = amount * switch (part) { .months => @as(i64, 1), .quarters => 3, .years => 12, else => unreachable };
                            if (months <= -120000 or months >= 120000) return error.DatetimeFieldOverflow;
                            const timestamp = try temporal.dateToTimestamp(date.date);
                            break :blk temporal.timestampToDate(try temporal.timestampPlus(timestamp, .{ .months = @intCast(months) }));
                        },
                    };
                    if (result < first or result > last) return error.DatetimeFieldOverflow;
                    return .{ .date = result };
                },
                .tds_isnull => {
                    const value = try eval(ctx, n.b);
                    return if (value == .null_value) eval(ctx, node(ctx, n.b).next) else value;
                },
                .overlaps, .overlaps_tz => return builtins.Builtins(config, @This()).call(ctx, n),
                .to_date, .to_number, .to_timestamp => return builtins.Builtins(config, @This()).call(ctx, n),
                .normalize, .is_normalized => return builtins.Builtins(config, @This()).call(ctx, n),
                .array_constructor, .array_subscript, .array_any, .array_length, .cardinality, .array_ndims, .array_dims, .array_lower, .array_upper,
                .array_append, .array_prepend, .array_cat, .array_to_string, .array_remove => return array_eval.ArrayEval(config, @This()).call(ctx, n),
                .array_position, .array_positions, .array_replace, .trim_array, .array_fill, .array_reverse, .array_sort, .array_sample, .array_shuffle,
                .string_to_array, .array_width_bucket, .array_set => return array_eval.ArrayEval(config, @This()).call(ctx, n),
                .ext_op, .inet_abbrev, .set_masklen, .hostmask, .inet_merge, .inet_same_family, .macaddr8_set7bit, .to_macaddr8, .to_macaddr, .mac_trunc, .geo_call => return types_ext_eval.TypesExt(config, @This()).call(ctx, n),
                .multirange_constructor, .multirange_of, .range_merge, .mr_call => return types_ext_eval.TypesExt(config, @This()).call(ctx, n),
                .xmlelement, .xmlforest, .xmlconcat, .xmlcomment, .xmlpi, .xmlroot => return types_ext_eval.TypesExt(config, @This()).xmlCall(ctx, n),
                .xml_name, .xml_attribute => return error.UnsupportedStatement,
                .chain, .chain_carry => unreachable,
                // SQL/XML XPath, IS DOCUMENT and table mapping (B11 wave 5).
                .xml_call => return xml_eval.XmlEval(config, @This()).call(ctx, n),
                .xmltable, .xmltable_namespace, .xmltable_column => return error.UnsupportedStatement,
                .jsonb_set, .jsonb_set_lax, .jsonb_insert, .jsonb_delete_path, .jsonb_strip_nulls, .jsonb_pretty, .to_json, .to_jsonb, .row_to_json, .jsonb_path_exists, .jsonb_path_match, .jsonb_path_query_array, .jsonb_path_query_first, .jsonb_exists_any, .jsonb_exists_all, .jsonb_minus_op, .jsonb_delete_path_op, .jsonb_exists_any_op, .jsonb_exists_all_op, .jsonb_path_exists_op, .jsonb_path_match_op => return json_eval.JsonEval(config, @This()).call(ctx, n),
                .json_build_object, .jsonb_build_object, .json_build_array, .jsonb_build_array => return jsonBuild(ctx, n),
                .regexp_match, .regexp_replace, .regexp_split_to_array, .regexp_count, .regexp_instr, .regexp_substr, .substring_regex, .substring_similar => return regex_eval.RegexEval(config, @This()).call(ctx, n),
                // A set-returning call reads the value exec is expanding.
                // Set-returning calls are expanded by Exec.projectSets.
                .json_set_call => return json_sets.Rows(config, @This()).compositeValue(ctx, n),
                .regexp_matches, .regexp_split_to_table, .jsonb_path_query, .srf_series, .srf_unnest, .srf_subscripts, .srf_expandarray, .srf_aclexplode, .srf_token_type, .srf_server_set => return error.UnsupportedStatement,
                .json_query_function => return json_eval.JsonEval(config, @This()).queryFunction(ctx, n),
                .json_constructor => return json_eval.JsonEval(config, @This()).constructor(ctx, n),
                .tsvector_length, .ts_strip, .ts_setweight, .tsvector_to_array, .array_to_tsvector, .ts_delete, .ts_filter, .ts_numnode, .ts_querytree => return textSearchUtility(ctx, n),
                // B11 wave 7 (functions lane): md5, encode, format, random, ...
                .builtin_immutable, .builtin_stable, .builtin_volatile => return functions_builtin.Eval(config, @This()).call(ctx, n),
                .is_json => {
                    // ExecEvalJsonIsPredicate: invalid text is false; jsonb
                    // keys are always unique.
                    const operand = try eval(ctx, n.b);
                    if (operand == .null_value) return .null_value;
                    // jsonb tags: 5 array, 6 object.
                    var tag: u8 = undefined;
                    var unique = true;
                    if (operand == .jsonb) {
                        tag = operand.jsonb.slice()[0];
                    } else {
                        const bytes = switch (operand) {
                            .bpchar => |*text| text.slice(),
                            .bytea => |*text| text.slice(),
                            else => operand.text.slice(),
                        };
                        // bytea is converted from UTF8 first (convert_from).
                        if (operand == .bytea) if (encoding_module.verify(encoding_module.utf8, bytes)) |failure| {
                            var list: [64]u8 = undefined;
                            if (ctx.session.report) |report| _ = report.begin(error.CharacterNotInRepertoire).message("invalid byte sequence for encoding \"UTF8\": {s}", .{encoding_module.byteList(bytes[failure.at..][0..failure.len], &list)});
                            return error.CharacterNotInRepertoire;
                        };
                        const inspected = J.inspectJson(bytes, ctx.session.control) catch |err| switch (err) {
                            error.InvalidTextRepresentation => return .{ .boolean = n.integer & 8 != 0 },
                            else => return err,
                        };
                        tag = @intFromEnum(inspected.tag);
                        unique = inspected.unique;
                    }
                    const kind_ok = switch (n.integer & 3) {
                        0 => true,
                        1 => tag == 5,
                        2 => tag == 6,
                        else => tag != 5 and tag != 6,
                    };
                    const holds = kind_ok and (n.integer & 4 == 0 or unique);
                    return .{ .boolean = holds != (n.integer & 8 != 0) };
                },
                .range_constructor, .range_lower, .range_upper, .isempty, .lower_inc, .upper_inc, .lower_inf, .upper_inf => return range_eval.RangeEval(config, @This()).call(ctx, n),
                .current_setting, .set_config, .pg_try_advisory_lock, .pg_try_advisory_lock_shared, .pg_try_advisory_xact_lock, .pg_try_advisory_xact_lock_shared, .pg_advisory_unlock, .pg_advisory_unlock_shared, .pg_backend_pid, .pg_trigger_depth, .pg_is_in_recovery, .pg_my_temp_schema, .pg_is_other_temp_schema, .pg_cancel_backend, .pg_terminate_backend => return sessionFunction(ctx, n),
                .pg_notify, .pg_advisory_lock, .pg_advisory_lock_shared, .pg_advisory_xact_lock, .pg_advisory_xact_lock_shared, .pg_advisory_unlock_all => return sessionFunction(ctx, n),
                .xmlparse, .xmlserialize, .xml_is_well_formed, .xml_is_well_formed_document, .xml_is_well_formed_content => {
                    const argument = try eval(ctx, n.b);
                    if (argument == .null_value) return .null_value;
                    // Bit 0: DOCUMENT; bit 1: XMLSERIALIZE ... INDENT.
                    const document = n.integer & 1 != 0;
                    switch (n.func) {
                        .xmlparse => {
                            const bytes = argument.text.slice();
                            if (document and !xml_module.validDocument(bytes)) return xml_eval.XmlEval(config, @This()).parseFailure(ctx, error.InvalidXmlDocument, bytes);
                            if (!document and !xml_module.validContent(bytes)) return xml_eval.XmlEval(config, @This()).parseFailure(ctx, error.InvalidXmlContent, bytes);
                            return .{ .xml = argument.text };
                        },
                        .xmlserialize => {
                            if (document and !xml_module.validDocument(argument.xml.slice())) return error.NotAnXmlDocument;
                            // The text, then an implicit length coercion
                            // (22001 rather than truncation).
                            const serialized = if (n.integer & 2 != 0) try xml_eval.XmlEval(config, @This()).indent(ctx, argument.xml.slice(), document) else V.Cell{ .text = argument.xml };
                            return Io.applyTypmod(try cast(serialized, .text, n.cast_type, -1, ctx.session), n.cast_type, n.typmod);
                        },
                        // xml_is_well_formed follows xmloption (B11 wave 5).
                        .xml_is_well_formed => return .{ .boolean = if (ctx.session.xml_document) xml_module.validDocument(argument.text.slice()) else xml_module.validContent(argument.text.slice()) },
                        .xml_is_well_formed_content => return .{ .boolean = xml_module.validContent(argument.text.slice()) },
                        else => return .{ .boolean = xml_module.validDocument(argument.text.slice()) },
                    }
                },
                .point_constructor, .box_constructor, .area, .center, .width, .height => {
                    if (n.planned_null) return .null_value;
                    const first = try eval(ctx, n.b);
                    const second_id = node(ctx, n.b).next;
                    const second: V.Cell = if (second_id == none) .null_value else try eval(ctx, second_id);
                    if (first == .null_value or (second_id != none and second == .null_value)) return .null_value;
                    return switch (n.func) {
                        .point_constructor => .{ .point = .{ .x = first.float8, .y = second.float8 } },
                        .box_constructor => .{ .box = geometric.fromCorners(first.point, second.point) },
                        .area => .{ .float8 = geometric.area(first.box) },
                        .width => .{ .float8 = geometric.width(first.box) },
                        .height => .{ .float8 = geometric.height(first.box) },
                        else => .{ .point = geometric.center(first.box) },
                    };
                },
                .inet_host, .masklen, .inet_family, .inet_network, .broadcast, .netmask => {
                    const argument = try eval(ctx, n.b);
                    if (argument == .null_value) return .null_value;
                    const address = &argument.inet;
                    return switch (n.func) {
                        .inet_host => blk: {
                            var full = address.*;
                            full.bits = full.maxBits();
                            var buffer: [64]u8 = undefined;
                            const shown = network.format(&full, false, &buffer);
                            if (shown.len > config.text_bytes) return error.TextCapacity;
                            var text: V.Text = .{ .len = shown.len };
                            @memcpy(text.bytes[0..shown.len], shown);
                            break :blk V.Cell{ .text = text };
                        },
                        .masklen => .{ .integer = address.bits },
                        .inet_family => .{ .integer = address.family },
                        .inet_network => .{ .inet = network.network(address) },
                        .broadcast => .{ .inet = network.broadcast(address) },
                        else => .{ .inet = network.netmask(address) },
                    };
                },
                .aggregate_pair => {
                    // Both inputs are evaluated; NULL skips the row (strict).
                    const y = try eval(ctx, n.b);
                    const x = try eval(ctx, node(ctx, n.b).next);
                    if (y == .null_value or x == .null_value) return .null_value;
                    if (comptime config.text_bytes < 16) {
                        return error.WorkspaceCapacity;
                    } else {
                        var pair: V.Text = .{ .len = 16 };
                        // Little-endian bytes through u64: the native SB0
                        // compiler rejects array/float @bitCast.
                        const y_bits: u64 = @bitCast(y.float8);
                        const x_bits: u64 = @bitCast(x.float8);
                        for (0..8) |i| {
                            pair.bytes[i] = @truncate(y_bits >> @intCast(i * 8));
                            pair.bytes[8 + i] = @truncate(x_bits >> @intCast(i * 8));
                        }
                        return .{ .text = pair };
                    }
                },
                .routine, .routine_param, .host_function => unreachable,
                // Exec.collectAggregate / jsonTableRows read their members (B11).
                .aggregate_input, .json_table, .json_table_passing, .json_table_column, .json_table_nested, .json_table_path_name => return error.UnsupportedStatement,
                .none, .mysql_ifnull => unreachable,
            }
        }

        // Thin dispatch keeps common values, arithmetic and routine calls
        // out of unrelated wide-cell branches, including in Debug builds.
        pub fn eval(ctx: *const Context, id: u16) Error!V.Cell {
            try stack_guard.check();
            try ctx.session.checkpoint();
            const n = node(ctx, id);
            return switch (n.kind) {
                .null_literal => .null_value,
                .bool_literal => .{ .boolean = n.boolean },
                .int_literal => .{ .integer = n.integer },
                .column => columnRef(ctx, n).*,
                .binary => if (temporalResult(n.ty)) evalBinary(ctx, n, id) catch |err| temporalRange(ctx, n, err) else evalBinary(ctx, n, id),
                .function => if (temporalResult(n.ty)) evalCallable(ctx, n) catch |err| temporalRange(ctx, n, err) else evalCallable(ctx, n),
                else => if (temporalResult(n.ty)) evalCompound(ctx, n, id) catch |err| temporalRange(ctx, n, err) else evalCompound(ctx, n, id),
            };
        }

        fn temporalResult(ty: ast.Type) bool {
            return ty == .interval or ty == .timestamp or ty == .timestamptz;
        }

        /// A temporal result past its type's range when nothing described
        /// it (22008): timestamp.c's "interval out of range" / "timestamp
        /// out of range", date2timestamp's "date out of range for timestamp".
        noinline fn temporalRange(ctx: *const Context, n: *const ast.Node, err: Error) Error {
            if (err != error.DatetimeFieldOverflow) return err;
            const report = ctx.session.report orelse return err;
            if (report.describes(err)) return err;
            const from_date = n.kind == .cast and n.a != none and node(ctx, n.a).ty == .date;
            _ = report.begin(err).message("{s}", .{if (n.ty == .interval) "interval out of range" else if (from_date) "date out of range for timestamp" else "timestamp out of range"});
            return err;
        }


        /// A long chain of binary operators (ast.Func.chain): its runs in
        /// order, each starting from the value of the one before. A loop,
        /// so the chain's length costs no stack.
        fn evalChain(ctx: *const Context, n: *const ast.Node) Error!V.Cell {
            var value = try eval(ctx, n.b);
            var local = ctx.*;
            local.carry = &value;
            var run = node(ctx, n.b).next;
            while (run != none) : (run = node(ctx, run).next) {
                const next = try eval(&local, run);
                value = next;
            }
            return value;
        }

        fn evalCallable(ctx: *const Context, n: *const ast.Node) Error!V.Cell {
            if (n.func == .chain) return evalChain(ctx, n);
            if (n.func == .chain_carry) return (ctx.carry orelse return error.InternalError).*;
            // A set-returning call of the select list reads the current row.
            for (ctx.set_values) |slot| {
                if (&ctx.pool.nodes[slot.node] == n) return slot.value.*;
            }
            switch (n.func) {
                    // Routine frames already own their parameters/records.
                    // Keep these reads and calls out of the scalar dispatcher's
                    // unrelated wide-cell temporaries on a bounded stack.
                    // A select-list set-returning call reads the row's value.
                    .routine => return if (n.boolean) error.UnsupportedStatement else routineCall(ctx, n),
                    .routine_param => return routineValue(ctx, n),
                    .host_function => return hostCall(ctx, n),
                    .lo_import, .lo_export => return evalLargeObjectFile(ctx, n) catch |err| readOnlyCall(ctx, err, n),
                    .lo_open, .lo_close, .loread, .lowrite, .lo_lseek, .lo_lseek64, .lo_tell, .lo_tell64, .lo_put => return evalLargeObjectDescriptor(ctx, n) catch |err| readOnlyCall(ctx, err, n),
                    .lo_truncate, .lo_truncate64, .lo_from_bytea, .lo_get, .lo_create, .lo_creat, .lo_unlink => return evalLargeObject(ctx, n) catch |err| readOnlyCall(ctx, err, n),
                    else => {},
            }
            // Functions evaluated outside evalFunction (other modules and the
            // catalog, session, sequence and text-search helpers) are called
            // from here through one call site, not through evalFunction:
            // their arguments recurse through eval and their hooks run below
            // it, and Debug gives evalFunction a slot for the result of every
            // call in its arms (about 77 KiB), which would sit between two
            // stack checks past stack_guard's Debug margin (RB-01). One call
            // site keeps this frame small too. evalFunction keeps the same
            // arms, so its switch stays total.
            const evaluate: *const fn (*const Context, *const ast.Node) Error!V.Cell = switch (n.func) {
                .lower, .upper, .initcap, .casefold, .char_length, .octet_length, .bit_length, .substring, .btrim, .ltrim, .rtrim, .strpos, .replace,
                .left, .right, .repeat, .reverse, .lpad, .rpad, .split_part, .starts_with, .ascii, .chr, .translate, .concat, .concat_ws, .quote_ident, .quote_literal,
                .overlay, .to_hex, .power, .ln, .log, .log10, .exp, .mod, .div, .pi, .degrees, .radians, .cbrt, .sin, .cos, .sind, .cosd, .tan, .cot, .asin, .acos, .atan, .atan2,
                .gcd, .lcm, .scale, .min_scale, .trim_scale, .width_bucket, .sinh, .cosh, .tanh, .asinh, .acosh, .atanh, .tand, .cotd, .asind, .acosd, .atand, .atan2d, .factorial,
                .extract, .extract_tz, .date_part, .date_part_tz, .date_trunc, .date_trunc_tz, .date_bin, .age, .age_tz, .justify_days, .justify_hours, .justify_interval, .make_date,
                .make_time, .make_timestamp, .make_timestamptz, .date_add, .date_subtract, .isfinite, .overlaps, .overlaps_tz, .to_date, .to_number, .to_timestamp, .normalize, .is_normalized => &builtins.Builtins(config, @This()).call,
                .builtin_immutable, .builtin_stable, .builtin_volatile => &functions_builtin.Eval(config, @This()).call,
                .array_constructor, .array_subscript, .array_any, .array_length, .cardinality, .array_ndims, .array_dims, .array_lower, .array_upper,
                .array_append, .array_prepend, .array_cat, .array_to_string, .array_remove, .array_position, .array_positions, .array_replace, .trim_array, .array_fill,
                .array_reverse, .array_sort, .array_sample, .array_shuffle, .string_to_array, .array_width_bucket, .array_set => &array_eval.ArrayEval(config, @This()).call,
                .ext_op, .inet_abbrev, .set_masklen, .hostmask, .inet_merge, .inet_same_family, .macaddr8_set7bit, .to_macaddr8, .to_macaddr, .mac_trunc, .geo_call,
                .multirange_constructor, .multirange_of, .range_merge, .mr_call => &types_ext_eval.TypesExt(config, @This()).call,
                .xmlelement, .xmlforest, .xmlconcat, .xmlcomment, .xmlpi, .xmlroot => &types_ext_eval.TypesExt(config, @This()).xmlCall,
                .xml_call => &xml_eval.XmlEval(config, @This()).call,
                .jsonb_set, .jsonb_set_lax, .jsonb_insert, .jsonb_delete_path, .jsonb_strip_nulls, .jsonb_pretty, .to_json, .to_jsonb, .row_to_json, .jsonb_path_exists, .jsonb_path_match,
                .jsonb_path_query_array, .jsonb_path_query_first, .jsonb_exists_any, .jsonb_exists_all, .jsonb_minus_op, .jsonb_delete_path_op, .jsonb_exists_any_op, .jsonb_exists_all_op,
                .jsonb_path_exists_op, .jsonb_path_match_op => &json_eval.JsonEval(config, @This()).call,
                .json_query_function => &json_eval.JsonEval(config, @This()).queryFunction,
                .json_constructor => &json_eval.JsonEval(config, @This()).constructor,
                .regexp_match, .regexp_replace, .regexp_split_to_array, .regexp_count, .regexp_instr, .regexp_substr, .substring_regex, .substring_similar => &regex_eval.RegexEval(config, @This()).call,
                .range_constructor, .range_lower, .range_upper, .isempty, .lower_inc, .upper_inc, .lower_inf, .upper_inf => &range_eval.RangeEval(config, @This()).call,
                .tsvector_length, .ts_strip, .ts_setweight, .tsvector_to_array, .array_to_tsvector, .ts_delete, .ts_filter, .ts_numnode, .ts_querytree => &textSearchUtility,
                .current_database, .current_schema, .current_schemas, .version, .pg_encoding_to_char, .to_regtype, .to_regclass, .to_regproc, .format_type, .pg_get_expr, .regclass_in, .regtype_in, .regclass_out, .regtype_out,
                .to_regnamespace, .regnamespace_in, .regnamespace_out, .to_regprocedure, .regprocedure_in, .regprocedure_out, .to_regrole, .regrole_in, .regrole_out,
                .to_regoper, .to_regoperator, .to_regcollation, .to_regtypemod, .regx_in, .regx_out,
                .acldefault, .pg_get_userbyid, .pg_tablespace_location, .pg_table_is_visible, .pg_function_is_visible, .pg_type_is_visible, .pg_get_indexdef, .pg_get_constraintdef, .pg_get_triggerdef, .pg_get_ruledef, .pg_get_viewdef, .pg_get_statisticsobjdef_columns, .pg_relation_is_publishable, .pg_get_partkeydef, .pg_partition_root, .pg_get_partition_constraintdef => &catalogValue,
                .satisfies_hash_partition => &satisfiesHashPartition,
                .current_setting, .set_config, .pg_try_advisory_lock, .pg_try_advisory_lock_shared, .pg_try_advisory_xact_lock, .pg_try_advisory_xact_lock_shared, .pg_advisory_unlock, .pg_advisory_unlock_shared, .pg_backend_pid, .pg_trigger_depth, .pg_is_in_recovery, .pg_my_temp_schema, .pg_is_other_temp_schema, .pg_cancel_backend, .pg_terminate_backend,
                .pg_notify, .pg_advisory_lock, .pg_advisory_lock_shared, .pg_advisory_xact_lock, .pg_advisory_xact_lock_shared, .pg_advisory_unlock_all => &sessionFunction,
                .mysql_date_add => &mysqlDateAdd,
                .nextval, .currval, .setval, .lastval, .identity_next => &sequenceValue,
                .pg_get_function_arguments, .pg_get_function_identity_arguments, .pg_get_function_result, .pg_get_function_sqlbody, .pg_get_functiondef, .pg_get_function_arg_default => &functionCatalogValue,
                .obj_description, .col_description, .shobj_description, .current_user, .session_user, .system_user => &objectText,
                .has_table_privilege, .has_column_privilege, .has_any_column_privilege, .has_schema_privilege,
                .has_sequence_privilege, .has_type_privilege, .pg_has_role, .has_database_privilege, .has_function_privilege,
                .has_language_privilege, .has_foreign_data_wrapper_privilege, .has_server_privilege, .has_tablespace_privilege,
                .has_parameter_privilege, .has_largeobject_privilege, .row_security_active => &privilegeInquiry,
                .makeaclitem => &makeAclItem,
                .json_build_object, .jsonb_build_object, .json_build_array, .jsonb_build_array => &jsonBuild,
                else => &evalFunction,
            };
            return evaluate(ctx, n);
        }

        /// Field selection from a record that may be older than its type
        /// (docs/SQL_COMPOSITE_VERSIONS.md). With composite_type_mismatch
        /// off a field may not be of the type it was bound to (CheckVarSlot-
        /// Compatibility's 42804).
        noinline fn versionedField(ctx: *const Context, n: *const ast.Node, base: *const V.Cell) Error!V.Cell {
            var fresh: V.Text = .{};
            const bytes = try Io.currentRecord(base.record.slice(), ctx.session, &fresh);
            const field = V.Records.field(bytes, @intCast(n.integer)) orelse return .null_value;
            if (field.cell != .null_value and @as(V.CellTag, field.cell) != V.cellTag(types.dataTypeOf(n.ty))) return error.TypeMismatch;
            return field.cell;
        }

        /// A bound row constructor's record (B11 wave 5, composite lane):
        /// a composite type's fields carry their declared typmods (the
        /// binder's field casts); an untyped field is text.
        fn evalRecord(ctx: *const Context, n: *const ast.Node) Error!V.Cell {
            if (n.ty != .record) return error.UnsupportedStatement;
            // A whole-row reference to a FROM item an outer join
            // NULL-extended is NULL, not a row of NULLs.
            if (n.star and n.b != none) {
                const first = node(ctx, n.b);
                if (first.kind == .column and first.relation < config.relations + 1) {
                    const owner = columnOwner(ctx, first);
                    if (!(owner.row != null and first.relation == 0) and owner.tuple[first.relation] == null) return .null_value;
                }
            } else if (n.star and n.a != none and node(ctx, n.a).kind == .catalog_tableoid) {
                // A whole row of no columns: its item's tableoid reference.
                const marker = node(ctx, n.a);
                const owner = columnOwner(ctx, marker);
                if (!(owner.row != null and marker.relation == 0) and owner.tuple[marker.relation] == null) return .null_value;
            }
            // A record longer than a cell is out of line (value-heap lane);
            // a field may spill while it is written (held).
            var out: V.Text = .{};
            var builder = try Io.recordBuilder(&out, types.recordTypeOid(n.typmod), ctx.session);
            errdefer builder.discard();
            var item = n.b;
            while (item != none) : (item = node(ctx, item).next) {
                const field = node(ctx, item);
                builder.hold();
                const cell = try eval(ctx, item);
                try builder.rejoin();
                // A record field keeps its composite type (records lane).
                const typmod: i32 = if (field.ty == .record) field.typmod else switch (field.kind) {
                    .cast, .column => field.typmod,
                    else => -1,
                };
                try builder.append(types.dataTypeOf(field.ty), typmod, &cell);
            }
            // An anonymous whole row of a derived table (or of a JOIN ...
            // USING alias) keeps its column names (PostgreSQL's blessed row
            // type), for row_to_json.
            if (n.integer > 0 and n.typmod <= 0) try appendFieldNames(ctx, n, &builder);
            try Io.finishRecord(&builder, ctx.session);
            return .{ .record = out };
        }

        fn appendFieldNames(ctx: *const Context, n: *const ast.Node, builder: *V.Records.Builder) Error!void {
            var current: ?*const Context = ctx;
            const hook = while (current) |entry| : (current = entry.outer) {
                if (entry.hook) |h| break h;
            } else return;
            const column_name = hook.column_name orelse return;
            const plan: u16 = @intCast(n.integer - 1);
            var count: usize = 0;
            var item = n.b;
            while (item != none) : (item = node(ctx, item).next) count += 1;
            for (0..count) |index| if (column_name(hook.ptr, plan, index) == null) return;
            for (0..count) |index| try builder.appendName(column_name(hook.ptr, plan, index).?);
        }

        /// A typed literal its type's input function rejects at run time
        /// (messages lane).
        noinline fn literalInputFailure(ctx: *const Context, err: Error, ty: ast.Type, text: *const V.Text) Error {
            const report = ctx.session.report orelse return err;
            messages.describeInput(report, err, ty, text.slice());
            return err;
        }

        /// pg_input_is_valid / pg_input_error_info (PostgreSQL 16 soft
        /// input; binder typeInputCheck): the value (text) through the
        /// input function of the call's cast target with its typmod, then
        /// the domain's checks. A data exception or constraint violation
        /// is soft: false, or its message, detail, hint and SQLSTATE from
        /// the diagnostics record (which is then cleared, so the statement
        /// does not report it); other errors are raised. A NULL value is
        /// NULL (strict); a valid one is true, or a record of NULLs.
        pub noinline fn inputCheck(ctx: *const Context, n: *const ast.Node, info: bool) Error!V.Cell {
            if (n.planned_null) return .null_value;
            const target = node(ctx, n.b);
            // A reg type's input function call carries the value in `b`.
            const value = try eval(ctx, if (target.kind == .function) target.b else target.a);
            if (value == .null_value) return .null_value;
            if (value != .text) return error.TypeMismatch;
            const input = value.text.slice();
            // A scalar's typmod applies after its input function (the
            // messages tell the two apart); arrays apply it per element.
            var typmod_failure = false;
            var bits: usize = 0;
            const failure: ?Error = blk: {
                if (target.kind == .cast and target.cast_type != .unknown and !target.flat_record_cast) {
                    const ty = target.cast_type;
                    // A user base type's typmod is its OID (its input function's).
                    const split = target.typmod >= 0 and !types.isArray(ty) and ty != .interval and ty != .record and !types.enumType(ty) and !types.userBaseType(ty) and !types.recordRangeType(ty);
                    const parsed = Io.parse(ty, if (split) -1 else target.typmod, input, ctx.session) catch |err| break :blk err;
                    const converted = if (split) Io.applyTypmodIn(parsed, ty, target.typmod, Io.spillRegion(ctx.session)) catch |err| {
                        typmod_failure = true;
                        if (parsed == .bits) bits = parsed.bits.len;
                        break :blk err;
                    } else parsed;
                    // A domain's CHECK that fails is soft; an error its
                    // expression raises (division by zero ...) is not.
                    if (target.domain_cast) coerceToDomain(ctx, target, &converted) catch |err| {
                        if (err != error.CheckViolation and err != error.NotNullViolation) return err;
                        break :blk err;
                    };
                } else {
                    _ = eval(ctx, n.b) catch |err| break :blk err;
                }
                break :blk null;
            };
            const err = failure orelse {
                if (!info) return .{ .boolean = true };
                return inputErrorRecord(ctx, &.{ .null_value, .null_value, .null_value, .null_value });
            };
            // regtypein's grammar error (parseTypeString) is not soft yet.
            if (err == error.Syntax and ((target.kind == .cast and target.cast_type == .regtype) or (target.kind == .function and target.func == .regtype_in))) return err;
            const state = messages.softInputState(err) orelse return err;
            var local_bytes: [512]u8 = undefined;
            var local: messages.Report = .{ .bytes = &local_bytes };
            const report = ctx.session.report orelse &local;
            defer if (report.describes(err)) report.reset();
            if (!info) return .{ .boolean = false };
            const ty = if (target.kind == .cast and target.cast_type != .unknown) target.cast_type else target.ty;
            if (typmod_failure and !report.describes(err)) messages.describeTypmod(report, err, ty, target.typmod, bits);
            if (!report.describes(err)) messages.describeInput(report, err, ty, input);
            if (!report.describes(err)) {
                _ = report.begin(err);
                messages.softInputMessage(report, err, messages.inputTypeName(ty), input);
            }
            const code = if (report.sqlstate()) |own| own[0..5] else state[0..];
            var cells: [4]V.Cell = undefined;
            for ([_]messages.Field{ .message, .detail, .hint }, 0..) |field, index| {
                const text = report.text(field);
                // A message quoting a long input is longer than a cell.
                cells[index] = if (text.len == 0 and field != .message) .null_value else .{ .text = try Io.textIn(text, ctx.session) };
            }
            cells[3] = try textCell(code);
            return inputErrorRecord(ctx, &cells);
        }

        /// pg_input_error_info's record (message, detail, hint, sql_error_code).
        fn inputErrorRecord(ctx: *const Context, cells: *const [4]V.Cell) Error!V.Cell {
            var out: V.Text = .{};
            var builder = try Io.recordBuilder(&out, types.record_oid, ctx.session);
            errdefer builder.discard();
            for (cells) |*cell| try builder.append(types.dataTypeOf(.text), -1, cell);
            try Io.finishRecord(&builder, ctx.session);
            return .{ .record = out };
        }

        /// dsqrt / numeric_sqrt of a negative number (messages lane).
        noinline fn negativeRoot(ctx: *const Context, err: Error) Error {
            if (err != error.InvalidArgumentForPowerFunction) return err;
            const report = ctx.session.report orelse return err;
            _ = report.begin(err).message("cannot take square root of a negative number", .{});
            return err;
        }

        fn evalCompound(ctx: *const Context, n: *const ast.Node, id: u16) Error!V.Cell {
            switch (n.kind) {
                .null_literal, .bool_literal, .int_literal => unreachable,
                .text_literal => {
                    if(n.ty==.date and n.date_bound) return .{.date=@intCast(n.integer)};
                    const text = try literalValue(ctx, n.text);
                    return switch (n.ty) {
                        .unknown, .text => .{ .text = text },
                        else => Io.parse(n.ty, n.typmod, text.slice(), ctx.session) catch |err| return literalInputFailure(ctx, err, n.ty, &text),
                    };
                },
                .decimal_literal => {
                    if (n.ty == .float4 or n.ty == .float8 or n.ty == .mysql_bigint_unsigned)
                        return Io.parse(n.ty, -1, n.name.span.slice(ctx.source), ctx.session);
                    const number = try Io.parse(.numeric, -1, n.name.span.slice(ctx.source), ctx.session);
                    return if (n.ty == .numeric or n.ty == .unknown) number else Io.cast(number, .numeric, n.ty, -1, ctx.session);
                },
                .column => unreachable,
                .catalog_tableoid => {
                    // A single-table row (columnRef) or a joined tuple.
                    const owner = columnOwner(ctx, n);
                    // A generated column's row is the one being written.
                    const present = (owner.row != null and n.relation == 0) or owner.tuple[n.relation] != null;
                    if (present and n.level == 0 and n.relation == 1 and ctx.old_tableoid != 0) return .{ .integer = ctx.old_tableoid };
                    if (present and n.level == 0 and ctx.row_tableoid != 0) return .{ .integer = ctx.row_tableoid };
                    return if (present) .{ .integer = n.integer } else .null_value;
                },
                .scalar_subquery, .exists_subquery, .in_subquery => {
                    const hook = ctx.hook orelse return error.UnsupportedStatement;
                    return hook.run(hook.ptr, ctx, id);
                },
                .aggregate => unreachable,
                .values_row, .default_value => return error.Syntax,
                .row_constructor => {
                    // A trigger's whole NEW / OLD row that this event has
                    // not (PL/pgSQL's null record variable) is NULL, not a
                    // row of NULLs.
                    if (n.star and n.b != none) {
                        const first = node(ctx, n.b);
                        if (first.kind == .function and first.func == .routine_param and first.relation != 0) if (routineFrame(ctx)) |frame| {
                            if ((if (first.relation == 1) frame.new else frame.old) == null) return .null_value;
                        };
                    }
                    return evalRecord(ctx, n);
                },
                .field_select => {
                    const base = try eval(ctx, n.a);
                    if (base == .null_value) return .null_value;
                    if (base != .record) return error.TypeMismatch;
                    if (n.distinct) return versionedField(ctx, n, &base);
                    // A field added to the type after the value was stored
                    // (ADD COLUMN on a table's row type) reads as NULL.
                    const field = V.Records.field(base.record.slice(), @intCast(n.integer)) orelse
                        return if (n.integer >= @import("record.sig").fieldCount(base.record.slice())) .null_value else error.ColumnNotFound;

                    return field.cell;
                },
                .row_compare, .row_in => return boolCell(try truth(ctx, id)),
                // Unwrapped by binding (only user routine calls accept one).
                .named_argument => return error.UnsupportedStatement,
                .and_op, .or_op, .not_op, .test_op, .between, .in_list, .like => return boolCell(try truth(ctx, id)),
                .unary => {
                    const value = try eval(ctx, n.a);
                    if (value == .null_value) return .null_value;
                    if (n.op == .pos) return value;
                    if (n.op == .bit_not) return .{ .integer = try checkRange(~value.integer, n.ty) };
                    if (value == .integer) return Io.negate(&value, n.ty) catch |err| return integerFailure(ctx, err, n.ty);
                    return Io.negate(&value, n.ty);
                },
                .binary => unreachable,
                .case_expr => {
                    var operand: V.Cell = .null_value;
                    if (n.a != none) operand = try eval(ctx, n.a);
                    var arm = n.b;
                    while (arm != none) : (arm = node(ctx, arm).next) {
                        const entry = node(ctx, arm);
                        const hit = if (n.a == none) (try truth(ctx, entry.a)) == true else blk: {
                            const candidate = try eval(ctx, entry.a);
                            // The arm's comparison collation (B11 wave 6).
                            if (entry.input_ctype == .indeterminate and operand != .null_value and candidate != .null_value) return indeterminateCollation(ctx, "string comparison");
                            break :blk compareOp(.eq, &operand, &candidate) == true;
                        };
                        if (hit) return eval(ctx, entry.b);
                    }
                    return if (n.c != none) eval(ctx, n.c) else .null_value;
                },
                .coalesce => {
                    var item = n.b;
                    while (item != none) : (item = node(ctx, item).next) {
                        const value = try eval(ctx, item);
                        if (value != .null_value) return value;
                    }
                    return .null_value;
                },
                .nullif => {
                    if (n.ty != node(ctx, n.a).ty) {
                        // The binder inserted a comparison-only cast. Retain
                        // its original operand, evaluating volatile values once.
                        const conversion = node(ctx, n.a);
                        @import("std").debug.assert(conversion.kind == .cast);
                        try ctx.session.checkpoint();
                        const original = try eval(ctx, conversion.a);
                        const left = try cast(original, n.ty, conversion.cast_type, conversion.typmod, ctx.session);
                        const right = try eval(ctx, n.b);
                        if (n.input_ctype == .indeterminate and left != .null_value and right != .null_value) return indeterminateCollation(ctx, "string comparison");
                        if (compareOp(.eq, &left, &right) == true) return .null_value;
                        return original;
                    }
                    const left = try eval(ctx, n.a);
                    const right = try eval(ctx, n.b);
                    if (n.input_ctype == .indeterminate and left != .null_value and right != .null_value) return indeterminateCollation(ctx, "string comparison");
                    if (compareOp(.eq, &left, &right) == true) return .null_value;
                    return left;
                },
                .cast => {
                    if (n.flat_record_cast) {
                        const row = node(ctx, n.a);
                        if (row.kind == .null_literal) return .null_value;
                        var record: V.Text = .{};
                        record.len = try flat_record.begin(&record.bytes, @intCast(n.integer));
                        var field = row.b;
                        while (field != none) : (field = node(ctx, field).next) {
                            const cell = try eval(ctx, field);
                            try flat_record.append(config, &record.bytes, &record.len, types.dataTypeOf(node(ctx, field).ty), &cell);
                        }
                        return .{ .bytea = record };
                    }
                    if(n.cast_type==.date and n.date_bound) {
                        // The binder already parsed this literal child. Keep
                        // its observable evaluation checkpoint, then borrow
                        // the exact day count without repeating conversion.
                        try ctx.session.checkpoint();return .{.date=@intCast(n.integer)};
                    }
                    const value = try eval(ctx, n.a);
                    if (n.typmod == ast.mysql_integer_cast_typmod) return Io.mysqlIntegerCast(value, n.cast_type);
                    var converted = try cast(value, node(ctx, n.a).ty, n.cast_type, n.typmod, ctx.session);
                    // int2vector / oidvector to an array (B11 wave 6).
                    const source_typmod = node(ctx, n.a).typmod;
                    // (int2vector[] / oidvector[] are text arrays marked so.)
                    const to_vector = (n.typmod == ast.int2vector_typmod or n.typmod == ast.oidvector_typmod) and n.cast_type != comptime types.arrayType(.text).?;
                    if (to_vector and converted == .array) {
                        // An array becoming an int2vector / oidvector.
                        if (source_typmod != n.typmod) converted = try Io.toVector(&converted, n.typmod == ast.oidvector_typmod, ctx.session);
                    } else if ((source_typmod == ast.int2vector_typmod or source_typmod == ast.oidvector_typmod) and converted == .array and !converted.array.indirect())
                        @import("array.sig").markVector(&converted.array.bytes, false);

                    if (n.domain_cast and n.nominal_array and n.integer != 0 and converted == .array) converted = try nestedArray(ctx, n, &converted);
                    if (n.domain_cast) try coerceToDomain(ctx, n, &converted);
                    return converted;
                },
                .at_zone => {
                    const value = try eval(ctx, n.a);
                    if (value == .null_value) return .null_value;
                    // AT LOCAL / timezone(x): no zone operand.
                    if (n.b == none) return Io.atLocal(&value, ctx.session);
                    const zone = try eval(ctx, n.b);
                    if (zone == .null_value) return .null_value;
                    if (zone == .interval) return Io.atZoneInterval(&value, zone.interval, ctx.session);
                    return Io.atZone(&value, zone.text.slice(), ctx.session);
                },
                .function => unreachable,
                // $n of an EXECUTEd SQL prepared statement (tx-session lane).
                .param => {
                    const raw = ctx.session.params orelse return error.UndefinedParameter;
                    const values: *const [config.statement_parameters]V.Cell = @ptrCast(@alignCast(raw));
                    if (n.integer < 1 or n.integer > config.statement_parameters) return error.UndefinedParameter;
                    return values[@intCast(n.integer - 1)];
                },
                .when_arm => unreachable,
            }
        }
    };
}
