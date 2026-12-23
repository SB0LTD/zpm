//! Evaluation of the JSONB modification, conversion and SQL/JSON path
//! functions (Layer 0, B11 json-agg lane), after jsonfuncs.c, jsonb.c,
//! json.c and jsonpath_exec.c:
//!   jsonb_set, jsonb_set_lax, jsonb_insert, jsonb_delete_path and #-,
//!   jsonb - text | integer | text[], ?| and ?&, jsonb_strip_nulls,
//!   jsonb_pretty, to_json, to_jsonb, jsonb_path_exists / match /
//!   query_array / query_first and the @? / @@ operators.
//!
//! `JsonEval(config, E)` is instantiated by expr.sig's `Eval` (`E`). Every
//! result is a fresh cell (Config.text_bytes), out of line in the statement
//! value region when longer and value memory is bound (TextCapacity
//! otherwise); path results build in memory claimed from the region's top
//! (Io.TopClaim). Text
//! array paths hold one element per JSONB nesting level that a setPath
//! can reach; a two-dimensional path is 2202E, a NULL element 22004 where
//! it is reached and a non-integer one over an array 22P02.
const std = @import("std");
const types = @import("types.sig");
const ast = @import("ast.sig");
const value = @import("value.sig");
const messages = @import("messages.sig");
const jsonb = @import("jsonb.sig");
const json_build = @import("json_build.sig");
const jsonpath = @import("jsonpath.sig");
const formats = @import("functions_format.sig");
const json_sets = @import("json_sets.sig");
const Error = types.Error;
const none = ast.none;

pub fn JsonEval(comptime config: types.Config, comptime E: type) type {
    const V = types.Values(config);
    const A = V.Arrays;
    const Io = value.Io(config);
    const J = Io.Documents;
    const JB = json_build.JsonBuild(config);
    const JP = jsonpath.Engine(config);
    const Sets = json_sets.Rows(config, E);
    return struct {
        fn node(ctx: *const E.Context, id: u16) *const ast.Node {
            return &ctx.pool.nodes[id];
        }

        /// The call's evaluated arguments (at most six).
        const Args = struct {
            cells: [6]V.Cell = undefined,
            count: usize = 0,
            any_null: bool = false,
        };

        fn arguments(ctx: *const E.Context, n: *const ast.Node, args: *Args) Error!void {
            var item = n.b;
            while (item != none) : (item = node(ctx, item).next) {
                if (args.count == args.cells.len) return error.UndefinedFunction;
                args.cells[args.count] = try E.eval(ctx, item);
                if (args.cells[args.count] == .null_value) args.any_null = true;
                args.count += 1;
            }
        }

        fn jsonbCell(buffer: *const J.Buffer) Error!V.Cell {
            if (buffer.len > config.text_bytes) return error.TextCapacity;
            var text: V.Text = .{ .len = buffer.len };
            @memcpy(text.bytes[0..buffer.len], buffer.bytes[0..buffer.len]);
            return .{ .jsonb = text };
        }

        /// Encoded jsonb bytes as a cell: inline when they fit, else out of
        /// line in the statement value region (value-heap lane).
        fn jsonbResult(bytes: []const u8, session: *const value.Session) Error!V.Cell {
            if (bytes.len <= config.text_bytes) {
                var text: V.Text = .{ .len = bytes.len };
                @memcpy(text.bytes[0..bytes.len], bytes);
                return .{ .jsonb = text };
            }
            return .{ .jsonb = try Io.textIn(bytes, session) };
        }

        /// A builder over claimed region memory, or the inline buffer.
        fn claimedBuffer(claim: *Io.TopClaim, session: *const value.Session, share: usize) J.Buffer {
            return .{ .wide = claim.take(session, share) };
        }

        /// The canonical form of the value built in `raw` (objects sorted):
        /// in place over claimed memory, else into `inline_out`.
        fn canonicalOf(raw: *J.Buffer, inline_out: *J.Buffer, control: ?*types.ExecutionControl) Error![]const u8 {
            if (raw.wide.len != 0) {
                const len = J.canonicalWide(raw.wide, raw.len, control) catch |err|
                    return if (err == error.TextCapacity) error.WorkspaceCapacity else err;
                return raw.wide[0..len];
            }
            try J.canonicalize(raw.bytes[0..raw.len], inline_out, control);
            return inline_out.bytes[0..inline_out.len];
        }

        /// The text output of the jsonb value at `at`, rendered into `memory`
        /// (claimed region bytes) or `inline_text`.
        fn renderOf(bytes: []const u8, at: usize, memory: []u8, inline_text: *V.Text) Error![]const u8 {
            var rendered: J.Text = .{ .bytes = if (memory.len != 0) memory else &inline_text.bytes };
            try J.render(bytes, at, &rendered);
            return rendered.bytes[0..rendered.len];
        }

        /// jsonb_set / jsonb_insert / #- whose document outgrows a cell:
        /// built again in the statement value region and kept there
        /// (value-heap lane).
        noinline fn setPathOutOfLine(ctx: *const E.Context, target: []const u8, steps: []const ?[]const u8, path_len: usize, op: J.PathOp, new_value: []const u8) Error!V.Cell {
            if (comptime config.text_bytes < @sizeOf(usize)) return error.TextCapacity;
            const region = Io.spillRegion(ctx.session) orelse return error.TextCapacity;
            const available = region.available();
            const len = J.setPathWide(target, steps, path_len, op, new_value, available, ctx.session.control) catch |err|
                return if (err == error.TextCapacity) error.WorkspaceCapacity else err;
            if (len > Io.outOfLineLimit(ctx.session)) return error.ProgramLimitExceeded;
            if (len > config.text_bytes) region.used += len;
            return .{ .jsonb = V.Text.fromValueBytes(available[0..len]) };
        }

        /// A subscript assignment whose document outgrows a cell: built
        /// again in the statement value region and kept there.
        noinline fn assignOutOfLine(ctx: *const E.Context, source: []const u8, steps: []const []const u8, replacement: []const u8) Error!V.Cell {
            if (comptime config.text_bytes < @sizeOf(usize)) return error.TextCapacity;
            const region = Io.spillRegion(ctx.session) orelse return error.TextCapacity;
            const available = region.available();
            const len = J.assignPathWide(source, steps, replacement, available, ctx.session.control) catch |err|
                return if (err == error.TextCapacity) error.WorkspaceCapacity else err;
            if (len > Io.outOfLineLimit(ctx.session)) return error.ProgramLimitExceeded;
            if (len > config.text_bytes) region.used += len;
            return .{ .jsonb = V.Text.fromValueBytes(available[0..len]) };
        }

        fn reportFailure(ctx: *const E.Context, err: Error, comptime format: []const u8, args: anytype) Error {
            if (ctx.session.report) |r| _ = r.begin(err).message(format, args);
            return err;
        }

        /// setPath's diagnostics (jsonfuncs.c setPath / setPathObject /
        /// setPathArray) for a failed jsonb_set / jsonb_insert / #- /
        /// jsonb_delete_path: the path walked as far as it reaches.
        fn describeSetPath(ctx: *const E.Context, err: Error, target: []const u8, path: []const ?[]const u8, op: J.PathOp) Error {
            const r = ctx.session.report orelse return err;
            var at: usize = 0;
            for (path, 0..) |maybe, level| {
                const step = maybe orelse {
                    _ = r.begin(error.NullValueNotAllowed).message("path element at position {d} is null", .{level + 1});
                    return error.NullValueNotAllowed;
                };
                const last = level + 1 == path.len;
                const tag: jsonb.Tag = @enumFromInt(target[at]);
                switch (tag) {
                    .object => {
                        var members = jsonb.Members.init(target, at);
                        const found = while (members.next()) |member| {
                            if (std.mem.eql(u8, member.key, step)) break member.value;
                        } else return err;
                        if (last) {
                            if (op == .insert_before or op == .insert_after) {
                                _ = r.begin(error.InvalidParameterValue).message("cannot replace existing key", .{}).hint("Try using the function jsonb_set to replace key value.", .{});
                                return error.InvalidParameterValue;
                            }
                            return err;
                        }
                        at = found;
                    },
                    .array => {
                        const trimmed = std.mem.trimStart(u8, step, " \t\n\r\x0b\x0c");
                        const index = std.fmt.parseInt(i32, trimmed, 10) catch {
                            _ = r.begin(error.InvalidTextRepresentation).message("path element at position {d} is not an integer: \"{s}\"", .{ level + 1, step });
                            return error.InvalidTextRepresentation;
                        };
                        if (last) return err;
                        const count: i64 = @intCast(jsonb.countAt(target, at));
                        const wanted: i64 = if (index < 0) count + index else index;
                        if (wanted < 0 or wanted >= count) return err;
                        var members = jsonb.Members.init(target, at);
                        var position: i64 = 0;
                        at = while (members.next()) |member| : (position += 1) {
                            if (position == wanted) break member.value;
                        } else return err;
                    },
                    else => return err,
                }
            }
            return err;
        }

        /// setPath's diagnostics for a failed subscript assignment
        /// (JB_PATH_FILL_GAPS | JB_PATH_CONSISTENT_POSITION): a negative
        /// index before the array's start, or a step into a scalar.
        fn describeAssign(ctx: *const E.Context, err: Error, source: []const u8, steps: []const []const u8) Error {
            if (err != error.InvalidParameterValue) return err;
            var at: usize = 0;
            for (steps, 0..) |step, level| {
                switch (@as(jsonb.Tag, @enumFromInt(source[at]))) {
                    .object => {
                        var members = jsonb.Members.init(source, at);
                        at = while (members.next()) |member| {
                            if (std.mem.eql(u8, member.key, step)) break member.value;
                        } else return err;
                    },
                    .array => {
                        const index = std.fmt.parseInt(i64, step, 10) catch return err;
                        const count: i64 = @intCast(jsonb.countAt(source, at));
                        if (index < 0 and -index > count) return reportFailure(ctx, error.InvalidParameterValue, "path element at position {d} is out of range: {d}", .{ level + 1, index });
                        const wanted = if (index < 0) count + index else index;
                        if (wanted >= count) return err;
                        var members = jsonb.Members.init(source, at);
                        var position: i64 = 0;
                        at = while (members.next()) |member| : (position += 1) {
                            if (position == wanted) break member.value;
                        } else return err;
                    },
                    else => {
                        if (ctx.session.report) |r| _ = r.begin(error.InvalidParameterValue).message("cannot replace existing key", .{}).detail("The path assumes key is a composite object, but it is a scalar value.", .{});
                        return error.InvalidParameterValue;
                    },
                }
            }
            return err;
        }

        fn scalarRoot(bytes: []const u8) bool {
            return bytes[0] != @intFromEnum(jsonb.Tag.array) and bytes[0] != @intFromEnum(jsonb.Tag.object);
        }

        const max_keys = config.text_bytes / 3 + 1;

        /// A text[] argument as slices; 2202E when `flat` and it has more
        /// than one dimension.
        fn textArray(cell: *const V.Cell, out: []?[]const u8, flat: bool) Error!usize {
            const bytes = cell.array.slice();
            if (flat and A.shape(bytes).ndim > 1) return error.ArraySubscriptError;
            return A.textSlices(bytes, out);
        }

        fn treatmentInvalid(ctx: *const E.Context) Error {
            return reportFailure(ctx, error.InvalidParameterValue, "null_value_treatment must be \"delete_key\", \"return_target\", \"use_json_null\", or \"raise_exception\"", .{});
        }

        pub fn call(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            if (n.planned_null) return .null_value;
            var args: Args = .{};
            try arguments(ctx, n, &args);
            const control = ctx.session.control;
            switch (n.func) {
                .jsonb_set, .jsonb_insert, .jsonb_delete_path, .jsonb_delete_path_op => {
                    if (args.any_null) return .null_value;
                    const target = args.cells[0].jsonb.slice();
                    var path: [J.max_path]?[]const u8 = undefined;
                    const path_len = try textArray(&args.cells[1], &path, true);
                    const deleting = n.func == .jsonb_delete_path or n.func == .jsonb_delete_path_op;
                    if (scalarRoot(target)) return reportFailure(ctx, error.InvalidParameterValue, "cannot {s} path in scalar", .{if (deleting) "delete" else "set"});
                    const flag = args.count > 3 and args.cells[3].boolean;
                    const create = n.func != .jsonb_set or args.count < 4 or flag;
                    if (n.func == .jsonb_set and jsonb.countAt(target, 0) == 0 and !create) return args.cells[0];
                    if (deleting and jsonb.countAt(target, 0) == 0) return args.cells[0];
                    if (path_len == 0) return args.cells[0];
                    const op: J.PathOp = switch (n.func) {
                        .jsonb_set => if (create) .create else .replace,
                        .jsonb_insert => if (flag) .insert_after else .insert_before,
                        else => .delete,
                    };
                    const new_value = if (deleting) "" else args.cells[2].jsonb.slice();
                    var out: J.Buffer = .{};
                    J.setPath(target, path[0..@min(path_len, path.len)], path_len, op, new_value, &out, control) catch |err| {
                        if (err != error.TextCapacity) return describeSetPath(ctx, err, target, path[0..@min(path_len, path.len)], op);
                        return setPathOutOfLine(ctx, target, path[0..@min(path_len, path.len)], path_len, op, new_value);
                    };
                    return jsonbCell(&out);
                },
                .jsonb_set_lax => {
                    // Not strict: target, path or create NULL give NULL; a
                    // NULL treatment is 22023; a NULL value follows it.
                    const create_null = args.count > 3 and args.cells[3] == .null_value;
                    if (args.cells[0] == .null_value or args.cells[1] == .null_value or create_null) return .null_value;
                    if (args.count > 4 and args.cells[4] == .null_value) return treatmentInvalid(ctx);
                    const target = args.cells[0].jsonb.slice();
                    var path: [J.max_path]?[]const u8 = undefined;
                    const path_len = try textArray(&args.cells[1], &path, true);
                    if (scalarRoot(target)) return reportFailure(ctx, error.InvalidParameterValue, "cannot set path in scalar", .{});
                    const create = args.count < 4 or args.cells[3].boolean;
                    var op: J.PathOp = if (create) .create else .replace;
                    var new_value: []const u8 = "";
                    const json_null = [1]u8{@intFromEnum(jsonb.Tag.null_value)};
                    if (args.cells[2] != .null_value) {
                        new_value = args.cells[2].jsonb.slice();
                    } else {
                        const treatment: []const u8 = if (args.count > 4) args.cells[4].text.slice() else "use_json_null";
                        if (types.same(treatment, "raise_exception")) {
                            if (ctx.session.report) |r| _ = r.begin(error.NullValueNotAllowed).message("JSON value must not be null", .{})
                                .detail("Exception was raised because null_value_treatment is \"raise_exception\".", .{})
                                .hint("To avoid, either change the null_value_treatment argument or ensure that an SQL NULL is not passed.", .{});
                            return error.NullValueNotAllowed;
                        }
                        if (types.same(treatment, "return_target")) return args.cells[0];
                        if (types.same(treatment, "use_json_null")) {
                            new_value = &json_null;
                        } else if (types.same(treatment, "delete_key")) {
                            op = .delete;
                        } else return treatmentInvalid(ctx);
                    }
                    if (op != .delete and jsonb.countAt(target, 0) == 0 and !create) return args.cells[0];
                    if (op == .delete and jsonb.countAt(target, 0) == 0) return args.cells[0];
                    if (path_len == 0) return args.cells[0];
                    var out: J.Buffer = .{};
                    J.setPath(target, path[0..@min(path_len, path.len)], path_len, op, new_value, &out, control) catch |err| {
                        if (err != error.TextCapacity) return describeSetPath(ctx, err, target, path[0..@min(path_len, path.len)], op);
                        return setPathOutOfLine(ctx, target, path[0..@min(path_len, path.len)], path_len, op, new_value);
                    };
                    return jsonbCell(&out);
                },
                .jsonb_minus_op => {
                    if (args.any_null) return .null_value;
                    const target = args.cells[0].jsonb.slice();
                    // A long document stays long (value-heap lane).
                    var claim: Io.TopClaim = .{};
                    defer claim.release();
                    var out = claimedBuffer(&claim, ctx.session, 2);
                    if (scalarRoot(target)) return reportFailure(ctx, error.InvalidParameterValue, "cannot delete from scalar", .{});
                    switch (args.cells[1]) {
                        .integer => |index| {
                            if (target[0] == @intFromEnum(jsonb.Tag.object)) return reportFailure(ctx, error.InvalidParameterValue, "cannot delete from object using integer index", .{});
                            try J.deleteIndex(target, index, &out, control);
                        },
                        .text => |*key| {
                            const keys = [1]?[]const u8{key.slice()};
                            try J.deleteKeys(target, &keys, &out, control);
                        },
                        else => {
                            var keys: [max_keys]?[]const u8 = undefined;
                            const count = try textArray(&args.cells[1], &keys, true);
                            if (scalarRoot(target)) return error.InvalidParameterValue;
                            if (count == 0) return args.cells[0];
                            try J.deleteKeys(target, keys[0..@min(count, keys.len)], &out, control);
                        },
                    }
                    return jsonbResult(out.written(), ctx.session);
                },
                .jsonb_exists_any, .jsonb_exists_all, .jsonb_exists_any_op, .jsonb_exists_all_op => {
                    if (args.any_null) return .null_value;
                    const target = args.cells[0].jsonb.slice();
                    var keys: [max_keys]?[]const u8 = undefined;
                    const count = try textArray(&args.cells[1], &keys, false);
                    const any = n.func == .jsonb_exists_any or n.func == .jsonb_exists_any_op;
                    for (keys[0..@min(count, keys.len)]) |key| {
                        const text = key orelse continue;
                        if (control) |c| try c.checkpoint();
                        const found = J.exists(target, text);
                        if (any and found) return .{ .boolean = true };
                        if (!any and !found) return .{ .boolean = false };
                    }
                    return .{ .boolean = !any };
                },
                .jsonb_strip_nulls => {
                    if (args.any_null) return .null_value;
                    var claim: Io.TopClaim = .{};
                    defer claim.release();
                    var out = claimedBuffer(&claim, ctx.session, 2);
                    try J.stripNulls(args.cells[0].jsonb.slice(), 0, args.count > 1 and args.cells[1].boolean, &out, control);
                    return jsonbResult(out.written(), ctx.session);
                },
                .jsonb_pretty => {
                    if (args.any_null) return .null_value;
                    var claim: Io.TopClaim = .{};
                    defer claim.release();
                    const memory = claim.take(ctx.session, 2);
                    var text: V.Text = .{};
                    var out: J.Text = .{ .bytes = if (memory.len != 0) memory else &text.bytes };
                    try J.pretty(args.cells[0].jsonb.slice(), 0, &out, 0, false, control);
                    return .{ .text = try Io.textIn(out.bytes[0..out.len], ctx.session) };
                },
                .row_to_json => {
                    if (args.cells[0] == .null_value) return .null_value;
                    // A result longer than a cell is out of line (Io.Growing).
                    var result: Io.Growing = undefined;
                    result.init(ctx.session);
                    const pretty = args.count > 1 and args.cells[1] == .boolean and args.cells[1].boolean;
                    JB.appendRecord(&result.out, &args.cells[0], pretty, false, ctx.session) catch |err| return result.failure(err);
                    return .{ .text = try result.finish(ctx.session) };
                },
                .to_json, .to_jsonb => {
                    if (args.any_null) return .null_value;
                    var result: Io.Growing = undefined;
                    result.init(ctx.session);
                    const jsonb_result = n.func == .to_jsonb;
                    JB.append(&result.out, &args.cells[0], node(ctx, n.b).ty, false, jsonb_result, ctx.session) catch |err| return result.failure(err);
                    if (jsonb_result) return result.finishJsonb(ctx.session);
                    return .{ .text = try result.finish(ctx.session) };
                },
                .jsonb_path_exists, .jsonb_path_match, .jsonb_path_query_array, .jsonb_path_query_first, .jsonb_path_exists_op, .jsonb_path_match_op => {
                    if (args.any_null) return .null_value;
                    const silent = n.func == .jsonb_path_exists_op or n.func == .jsonb_path_match_op or (args.count > 3 and args.cells[3].boolean);
                    const vars: ?[]const u8 = if (args.count > 2) args.cells[2].jsonb.slice() else null;
                    return pathCall(n.func, args.cells[0].jsonb.slice(), args.cells[1].text.slice(), vars, silent, timeZoneCall(ctx, n), ctx.session);
                },
                else => return error.UnsupportedStatement,
            }
        }

        const Collect = struct {
            mode: enum { exists, match, array, first },
            /// Strict exists: every item is evaluated (any error counts).
            strict: bool = false,
            out: *J.Buffer,
            count: usize = 0,
            first_tag: jsonb.Tag = .null_value,
        };

        fn collectEmit(raw: ?*anyopaque, item: JP.Item) Error!bool {
            const state: *Collect = @ptrCast(@alignCast(raw.?));
            state.count += 1;
            switch (state.mode) {
                .exists => return !state.strict,
                .match => {
                    if (state.count == 1) state.first_tag = JP.tagOf(item);
                    return state.count > 1;
                },
                .array => {
                    try state.out.append(item.bytes[item.at..][0..jsonb.sizeAt(item.bytes, item.at)]);
                    return false;
                },
                // jsonb_path_query_first evaluates the whole path (its
                // errors raise) and keeps the first item.
                .first => {
                    if (state.count == 1) try state.out.append(item.bytes[item.at..][0..jsonb.sizeAt(item.bytes, item.at)]);
                    return false;
                },
            }
        }

        /// jsonb_path_*_tz: the call's name ends in `_tz`.
        fn timeZoneCall(ctx: *const E.Context, n: *const ast.Node) bool {
            var buffer: [64]u8 = undefined;
            const name = identifier(ctx, n.name, &buffer) catch return false;
            return name.len > 3 and types.same(name[name.len - 3 ..], "_tz");
        }

        /// One SQL/JSON path evaluation (jsonb_path_* and @? / @@): a
        /// silent call turns suppressible errors into NULL.
        pub fn pathCall(func: ast.Func, document: []const u8, text: []const u8, vars: ?[]const u8, silent: bool, use_tz: bool, session: *const value.Session) Error!V.Cell {
            var path: JP.P = undefined;
            try path.parse(text, session.control);
            var context: JP.Context = undefined;
            try JP.init(&context, &path, document, vars, session.control, session);
            defer JP.done(&context);
            context.use_tz = use_tz;
            // Found items may outgrow a cell (value-heap lane).
            var claim: Io.TopClaim = .{};
            defer claim.release();
            var out = claimedBuffer(&claim, session, 2);
            var header: usize = 0;
            var state: Collect = .{ .out = &out, .mode = switch (func) {
                .jsonb_path_exists, .jsonb_path_exists_op => .exists,
                .jsonb_path_match, .jsonb_path_match_op => .match,
                .jsonb_path_query_array => .array,
                else => .first,
            } };
            if (state.mode == .array) header = try J.beginContainer(&out, false);
            if (state.mode == .exists) {
                // executeJsonPath: strict mode needs the complete list to
                // check that no item fails; lax mode keeps no list.
                state.strict = !path.lax;
                context.discard_results = path.lax;
            }
            const sink: JP.Sink = .{ .context = &state, .emit = collectEmit };
            // A silent error ends the evaluation: exists and match give
            // NULL, the array and first forms what was found before it.
            const failed = run: {
                _ = JP.run(&context, &sink) catch |err| {
                    if (silent and jsonpath.suppressible(err)) break :run true;
                    return err;
                };
                break :run false;
            };
            if (failed and (state.mode == .exists or state.mode == .match)) return .null_value;
            switch (state.mode) {
                .exists => return .{ .boolean = state.count != 0 },
                .match => {
                    if (state.count == 1) switch (state.first_tag) {
                        .true_value => return .{ .boolean = true },
                        .false_value => return .{ .boolean = false },
                        .null_value => return .null_value,
                        else => {},
                    };
                    if (silent) return .null_value;
                    if (session.report) |report| _ = report.begin(error.SingletonSqlJsonItemRequired).message("single boolean result is expected", .{});
                    return error.SingletonSqlJsonItemRequired;
                },
                .array => {
                    try J.endContainer(&out, header, state.count);
                    var canonical: J.Buffer = .{};
                    return jsonbResult(try canonicalOf(&out, &canonical, session.control), session);
                },
                .first => {
                    if (state.count == 0) return .null_value;
                    return jsonbResult(out.written(), session);
                },
            }
        }

        const RowState = struct {
            context: *anyopaque,
            row: *const fn (*anyopaque, *const V.Cell) Error!bool,
            session: *const value.Session,
            stopped: bool = false,
        };

        fn rowItemEmit(raw: ?*anyopaque, item: JP.Item) Error!bool {
            const state: *RowState = @ptrCast(@alignCast(raw.?));
            const cell = try jsonbResult(item.bytes[item.at..][0..jsonb.sizeAt(item.bytes, item.at)], state.session);
            if (!try state.row(state.context, &cell)) state.stopped = true;
            return state.stopped;
        }

        /// The rows of jsonb_path_query (wave 4 text-json): every item the
        /// path yields, in order; NULL arguments give none, and a silent
        /// call ends quietly at a suppressible error.
        pub fn pathRows(ctx: *const E.Context, n: *const ast.Node, context: *anyopaque, row: *const fn (*anyopaque, *const V.Cell) Error!bool) Error!void {
            var args: Args = .{};
            try arguments(ctx, n, &args);
            if (args.any_null) return;
            const session = ctx.session;
            const silent = args.count > 3 and args.cells[3].boolean;
            const vars: ?[]const u8 = if (args.count > 2) args.cells[2].jsonb.slice() else null;
            var path: JP.P = undefined;
            try path.parse(args.cells[1].text.slice(), session.control);
            var evaluation: JP.Context = undefined;
            try JP.init(&evaluation, &path, args.cells[0].jsonb.slice(), vars, session.control, session);
            defer JP.done(&evaluation);
            evaluation.use_tz = timeZoneCall(ctx, n);
            evaluation.quiet = ctx.planning;
            var state: RowState = .{ .context = context, .row = row, .session = session };
            const sink: JP.Sink = .{ .context = &state, .emit = rowItemEmit };
            _ = JP.run(&evaluation, &sink) catch |err| {
                if (silent and jsonpath.suppressible(err)) return;
                return err;
            };
        }

        /// jsonb[...] (jsonb_get_element): keys of objects, integer indexes
        /// of arrays (negative from the end; a non-integer step is NULL),
        /// NULL when a step is missing, NULL or reaches a scalar.
        pub fn subscriptFetch(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            const base = try E.eval(ctx, n.b);
            var item = node(ctx, n.b).next;
            var cells: [J.max_path]V.Cell = undefined;
            var count: usize = 0;
            while (item != none) : (item = node(ctx, item).next) {
                if (count == cells.len) return error.StatementTooComplex;
                cells[count] = try E.eval(ctx, item);
                count += 1;
            }
            if (base == .null_value) return .null_value;
            const bytes = base.jsonb.slice();
            var at: usize = 0;
            for (cells[0..count]) |*cell| {
                if (cell.* == .null_value) return .null_value;
                switch (@as(jsonb.Tag, @enumFromInt(bytes[at]))) {
                    .object => {
                        if (cell.* == .integer) return .null_value;
                        const key = cell.text.slice();
                        var members = jsonb.Members.init(bytes, at);
                        const found = while (members.next()) |member| {
                            if (types.same(member.key, key)) break member.value;
                        } else return .null_value;
                        at = found;
                    },
                    .array => {
                        const length: i64 = @intCast(jsonb.countAt(bytes, at));
                        var index: i64 = switch (cell.*) {
                            .integer => |value_index| value_index,
                            else => J.pathIndex(cell.text.slice()) orelse return .null_value,
                        };
                        if (index < 0) index += length;
                        if (index < 0 or index >= length) return .null_value;
                        var members = jsonb.Members.init(bytes, at);
                        var position: i64 = 0;
                        while (members.next()) |member| : (position += 1) {
                            if (position == index) {
                                at = member.value;
                                break;
                            }
                        }
                    },
                    else => return .null_value,
                }
            }
            return jsonbResult(bytes[at..][0..jsonb.sizeAt(bytes, at)], ctx.session);
        }

        /// UPDATE SET j[...] = v over jsonb (jsonb_subscript_assign): a NULL
        /// column becomes an empty array (first subscript an integer) or
        /// object, a NULL value is JSON null, a NULL subscript 22004.
        pub fn subscriptAssign(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            const base = try E.eval(ctx, n.b);
            const value_id = node(ctx, n.b).next;
            const assigned = try E.eval(ctx, value_id);
            var texts: [J.max_path][24]u8 = undefined;
            var steps: [J.max_path][]const u8 = undefined;
            var cells: [J.max_path]V.Cell = undefined;
            var count: usize = 0;
            var item = node(ctx, value_id).next;
            const expect_array = item != none and node(ctx, item).ty == .int4;
            while (item != none) : (item = node(ctx, item).next) {
                if (count == steps.len) return error.StatementTooComplex;
                cells[count] = try E.eval(ctx, item);
                switch (cells[count]) {
                    .null_value => return reportFailure(ctx, error.NullValueNotAllowed, "jsonb subscript in assignment must not be null", .{}),
                    .integer => |index| {
                        const text = @import("std").fmt.bufPrint(&texts[count], "{d}", .{index}) catch return error.TextCapacity;
                        steps[count] = text;
                    },
                    else => steps[count] = cells[count].text.slice(),
                }
                count += 1;
            }
            var empty: [5]u8 = .{ @intFromEnum(if (expect_array) jsonb.Tag.array else jsonb.Tag.object), 0, 0, 0, 0 };
            const source: []const u8 = if (base == .null_value) &empty else base.jsonb.slice();
            const null_value = [_]u8{@intFromEnum(jsonb.Tag.null_value)};
            const replacement: []const u8 = if (assigned == .null_value) &null_value else assigned.jsonb.slice();
            var out: J.Buffer = .{};
            J.assignPath(source, steps[0..count], replacement, &out, ctx.session.control) catch |err| {
                if (err != error.TextCapacity) return describeAssign(ctx, err, source, steps[0..count]);
                return assignOutOfLine(ctx, source, steps[0..count], replacement);
            };
            return jsonbCell(&out);
        }

        // ---- JSON_TABLE (B11 json-agg lane) ---------------------------------

        pub const RowSink = struct {
            context: *anyopaque,
            row: *const fn (*anyopaque, []const V.Cell) Error!void,
        };

        /// Errors a column's ON ERROR behavior (and the table's EMPTY ON
        /// ERROR for the row path) handles: SQL/JSON errors and the
        /// conversion errors of the column type's input function. A missing
        /// variable, capacities and cancellation always propagate.
        pub fn catchable(err: Error) bool {
            if (jsonpath.suppressible(err)) return true;
            return switch (err) {
                error.InvalidTextRepresentation, error.StringDataRightTruncation, error.IntegerOverflow, error.InvalidDatetimeFormat,
                error.DatetimeFieldOverflow, error.IntervalFieldOverflow, error.MoreThanOneSqlJsonItem, error.SqlJsonScalarRequired,
                error.NoSqlJsonItem, error.InvalidParameterValue, error.CannotCoerce, error.StringDataLengthMismatch => true,
                else => false,
            };
        }

        const TableState = struct {
            ctx: *const E.Context,
            table: *const ast.Node,
            names: []const V.Name,
            tys: []const types.Type,
            typmods: []const i32,
            vars: ?[]const u8,
            sink: RowSink,
            error_on_error: bool,
            /// PASSING date / time values as datetime items.
            typed_vars: []const JP.TypedVar = &.{},
            /// The row being built (JSON_TABLE only), one cell per column.
            cells: []V.Cell = &.{},
            ordinal: i64 = 0,
            rows: usize = 0,
            depth: usize = 0,
            /// The column's own path failed to parse (never ON ERROR's).
            path_failed: bool = false,
            /// The path ran: errors now come from the coercion to the
            /// column type (a domain's CHECK expression is not soft).
            coercing: bool = false,
        };

        fn countEmit(raw: ?*anyopaque, _: JP.Item) Error!bool {
            const state: *TableState = @ptrCast(@alignCast(raw.?));
            state.rows += 1;
            return false;
        }

        /// The output columns of a JSON_TABLE level, its NESTED levels
        /// included (depth first, as the binder flattened them).
        fn levelWidth(ctx: *const E.Context, first: u16) usize {
            var width: usize = 0;
            var member = first;
            while (member != none) : (member = node(ctx, member).next) {
                const n = node(ctx, member);
                if (n.func == .json_table_column) width += 1 else if (n.func == .json_table_nested) width += levelWidth(ctx, n.b);
            }
            return width;
        }

        /// One level's row items: each item numbers its FOR ORDINALITY
        /// columns within the parent row.
        const Level = struct { state: *TableState, first: u16, base: usize, ordinal: i64 = 0 };

        fn levelEmit(raw: ?*anyopaque, item: JP.Item) Error!bool {
            const level: *Level = @ptrCast(@alignCast(raw.?));
            level.ordinal += 1;
            try levelRow(level.state, level.first, level.base, item, level.ordinal);
            return false;
        }

        /// A row item of one level: its own columns, then each NESTED level
        /// in turn (sibling rows are a UNION, the other siblings' columns
        /// NULL); a row whose nested levels produce nothing is emitted once
        /// with their columns NULL (the parent / child outer join).
        /// The level's own columns come first, then each NESTED level's
        /// (the binder's order; round 11 json).
        fn levelRow(state: *TableState, first: u16, base: usize, item: JP.Item, ordinal: i64) Error!void {
            var own: usize = 0;
            var member = first;
            while (member != none) : (member = node(state.ctx, member).next) {
                if (node(state.ctx, member).func == .json_table_column) own += 1;
            }
            var column = base;
            var nested_at = base + own;
            member = first;
            var nested = false;
            while (member != none) : (member = node(state.ctx, member).next) {
                const n = node(state.ctx, member);
                if (n.func == .json_table_column) {
                    state.cells[column] = try columnValue(state, n, item, ordinal, state.names[column].slice(), .{ .ty = state.tys[column], .typmod = state.typmods[column], .domain = n.nominal });
                    column += 1;
                } else if (n.func == .json_table_nested) {
                    const width = levelWidth(state.ctx, n.b);
                    @memset(state.cells[nested_at..][0..width], .null_value);
                    nested_at += width;
                    nested = true;
                }
            }
            if (!nested) return state.sink.row(state.sink.context, state.cells);
            var emitted = false;
            nested_at = base + own;
            member = first;
            while (member != none) : (member = node(state.ctx, member).next) {
                const n = node(state.ctx, member);
                if (n.func == .json_table_nested) {
                    const width = levelWidth(state.ctx, n.b);
                    if (try nestedRows(state, n, item, nested_at)) emitted = true;
                    @memset(state.cells[nested_at..][0..width], .null_value);
                    nested_at += width;
                }
            }
            if (!emitted) try state.sink.row(state.sink.context, state.cells);
        }

        /// A NESTED level over its parent's row item. Its path is evaluated
        /// completely first: an error gives the level no rows (EMPTY ON
        /// ERROR) or propagates (ERROR ON ERROR), never partial rows.
        fn nestedRows(state: *TableState, nested: *const ast.Node, item: JP.Item, base: usize) Error!bool {
            if (state.depth + 1 >= ast.json_table_nesting) return error.StatementTooComplex;
            state.depth += 1;
            defer state.depth -= 1;
            const ctx = state.ctx;
            const path_cell = try E.eval(ctx, nested.c);
            if (path_cell == .null_value) return false;
            const control = ctx.session.control;
            var path: JP.P = undefined;
            path.parse(path_cell.text.slice(), control) catch |err| return pathFailure(ctx.session, err, path_cell.text.slice());
            var evaluation: JP.Context = undefined;
            var counting: TableState = state.*;
            counting.rows = 0;
            {
                try JP.initItem(&evaluation, &path, item, state.vars, control, ctx.session);
                evaluation.typed_vars = state.typed_vars;
                defer JP.done(&evaluation);
                const counter: JP.Sink = .{ .context = &counting, .emit = countEmit };
                _ = JP.run(&evaluation, &counter) catch |err| {
                    if (!state.error_on_error and jsonpath.suppressible(err)) return false;
                    return err;
                };
            }
            if (counting.rows == 0) return false;
            var level: Level = .{ .state = state, .first = nested.b, .base = base };
            try JP.initItem(&evaluation, &path, item, state.vars, control, ctx.session);
            evaluation.typed_vars = state.typed_vars;
            defer JP.done(&evaluation);
            const emitter: JP.Sink = .{ .context = &level, .emit = levelEmit };
            _ = try JP.run(&evaluation, &emitter);
            return level.ordinal != 0;
        }

        /// An identifier as written: unquoted folds to lower case; quoted
        /// keeps its case and collapses `""`.
        fn identifier(ctx: *const E.Context, ident: ast.Ident, out: *[64]u8) Error![]const u8 {
            const raw = ident.span.slice(ctx.source);
            var len: usize = 0;
            var index: usize = 0;
            while (index < raw.len) : (index += 1) {
                if (len == out.len) return error.NameCapacity;
                var c = raw[index];
                if (ident.quoted) {
                    if (c == '"' and index + 1 < raw.len and raw[index + 1] == '"') index += 1;
                } else c = types.lower(c);
                out[len] = c;
                len += 1;
            }
            return out[0..len];
        }

        /// The rows of JSON_TABLE node `id`: the row path over the context
        /// item (PASSING values as variables); per item every column in
        /// order. A row path error gives no rows (EMPTY ON ERROR, the
        /// default) or propagates (ERROR ON ERROR); it is found by a first
        /// counting pass, so no partial rows are ever produced.
        pub fn jsonTable(ctx: *const E.Context, id: u16, names: []const V.Name, tys: []const types.Type, typmods: []const i32, sink: RowSink) Error!void {
            const table = node(ctx, id);
            const document = try E.eval(ctx, table.a);
            if (document == .null_value) return;
            const path_cell = try E.eval(ctx, table.c);
            if (path_cell == .null_value) return;
            const control = ctx.session.control;
            const vars_cell = try passingObject(ctx, table.b);
            const vars: ?[]const u8 = if (vars_cell == .jsonb) vars_cell.jsonb.slice() else null;
            var path: JP.P = undefined;
            path.parse(path_cell.text.slice(), control) catch |err| return pathFailure(ctx.session, err, path_cell.text.slice());
            var cells: [config.columns]V.Cell = undefined;
            var state: TableState = .{ .ctx = ctx, .table = table, .names = names, .tys = tys, .typmods = typmods, .vars = vars, .sink = sink, .error_on_error = table.integer & 1 != 0, .cells = cells[0..names.len] };
            var typed: TypedVars = .{};
            state.typed_vars = try typed.fill(ctx, table.b);
            {
                var counting: JP.Context = undefined;
                try JP.init(&counting, &path, document.jsonb.slice(), vars, control, ctx.session);
                counting.typed_vars = state.typed_vars;
                defer JP.done(&counting);
                const counter: JP.Sink = .{ .context = &state, .emit = countEmit };
                _ = JP.run(&counting, &counter) catch |err| {
                    if (!state.error_on_error and jsonpath.suppressible(err)) return;
                    return err;
                };
            }
            if (state.rows == 0) return;
            var rows: JP.Context = undefined;
            try JP.init(&rows, &path, document.jsonb.slice(), vars, control, ctx.session);
            defer JP.done(&rows);
            var level: Level = .{ .state = &state, .first = table.b, .base = 0 };
            const emitter: JP.Sink = .{ .context = &level, .emit = levelEmit };
            _ = try JP.run(&rows, &emitter);
        }

        /// JSON_OBJECT / JSON_ARRAY (json_build_object / json_build_array
        /// text, or jsonb), JSON_SCALAR (to_json; NULL stays NULL) and
        /// JSON_SERIALIZE (the JSON text). A NULL key is 22004, a repeated
        /// key with WITH UNIQUE KEYS 22030.
        pub fn constructor(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            const jsonb_result = n.ty == .jsonb;
            const session = ctx.session;
            // A result longer than a cell is out of line (Io.Growing).
            var result: Io.Growing = undefined;
            result.init(session);
            var evaluating = false;
            const built = constructorInto(ctx, n, &result, &evaluating) catch |err| {
                if (evaluating) {
                    result.discard();
                    return err;
                }
                return result.failure(err);
            };
            if (!built) {
                result.discard();
                return .null_value;
            }
            if (jsonb_result) return result.finishJsonb(session);
            const cell: V.Cell = .{ .text = try result.finish(session) };
            if (n.ty == .json or n.ty == .text) return cell;
            // RETURNING bytea: the UTF8 text's bytes.
            if (n.ty == .bytea) return .{ .bytea = cell.text };
            // RETURNING varchar(n) / char(n): an over-long result is 22001.
            const typed = Io.applyTypmod(try Io.cast(cell, .text, n.ty, -1, session), n.ty, n.typmod) catch |err| {
                if (session.report) |report| if (!report.describes(err)) messages.describeTypmod(report, err, n.ty, n.typmod, 0);
                return err;
            };
            // RETURNING a domain: its constraints (round 11 json).
            if (n.nominal != 0) try value.checkDomain(session, n.nominal, &typed);
            return typed;
        }

        /// An argument of a constructor, evaluated with the output so far
        /// held (it may spill into the statement value region itself).
        fn heldEval(ctx: *const E.Context, id: u16, result: *Io.Growing, evaluating: *bool) Error!V.Cell {
            result.hold();
            evaluating.* = true;
            const cell = try E.eval(ctx, id);
            evaluating.* = false;
            try result.rejoin();
            return cell;
        }

        /// The constructor's JSON text into `result`; false: a NULL result.
        fn constructorInto(ctx: *const E.Context, n: *const ast.Node, result: *Io.Growing, evaluating: *bool) Error!bool {
            const form = n.integer & 3;
            const absent = n.integer & 4 != 0;
            const unique = n.integer & 8 != 0;
            const jsonb_result = n.ty == .jsonb;
            const session = ctx.session;
            const out = &result.out;
            switch (form) {
                2, 3 => {
                    const argument = try heldEval(ctx, n.b, result, evaluating);
                    if (argument == .null_value) return false;
                    const ty = node(ctx, n.b).ty;
                    if (form == 3) {
                        if (argument == .jsonb) {
                            var rendered: J.Text = .{ .bytes = out.bytes[out.len..] };
                            J.render(argument.jsonb.slice(), 0, &rendered) catch |err| return if (err == error.TextCapacity) out.overflow() else err;
                            out.len += rendered.len;
                        } else {
                            const bytes = switch (argument) {
                                .bpchar => |*text| text.slice(),
                                .bytea => |*text| text.slice(),
                                else => argument.text.slice(),
                            };
                            if (ty != .json) try J.validateJsonControlled(bytes, session.control);
                            // JSON(... WITH UNIQUE KEYS): duplicate keys are 22030.
                            if (n.integer & 8 != 0 and !(try J.inspectJson(bytes, session.control)).unique) {
                                if (session.report) |r| _ = r.begin(error.DuplicateJsonObjectKeyValue).message("duplicate JSON object key value", .{});
                                return error.DuplicateJsonObjectKeyValue;
                            }
                            try out.append(bytes);
                        }
                    } else try JB.append(out, &argument, ty, false, jsonb_result, session);
                },
                0 => {
                    try out.byte('{');
                    // Rendered keys (also of skipped pairs) for WITH UNIQUE KEYS.
                    var key_bytes: [JB.buffer_bytes]u8 = undefined;
                    var key_out: json_build.Out = .{ .bytes = &key_bytes };
                    var keys: [64][2]usize = undefined;
                    var key_count: usize = 0;
                    var first = true;
                    var key_index: usize = 0;
                    var item = n.b;
                    while (item != none) {
                        const key_id = item;
                        const value_id = node(ctx, key_id).next;
                        const key = try heldEval(ctx, key_id, result, evaluating);
                        if (key == .null_value) {
                            // json_build_object_worker / jsonb's (JSON_OBJECT).
                            if (session.report) |r| {
                                if (jsonb_result) {
                                    _ = r.begin(error.InvalidParameterValue).message("argument {d}: key must not be null", .{key_index * 2 + 1});
                                    return error.InvalidParameterValue;
                                }
                                _ = r.begin(error.NullValueNotAllowed).message("null value not allowed for object key", .{});
                            }
                            return error.NullValueNotAllowed;
                        }
                        key_index += 1;
                        const value_cell = try heldEval(ctx, value_id, result, evaluating);
                        item = node(ctx, value_id).next;
                        const key_ty = node(ctx, key_id).ty;
                        if (unique) {
                            const key_start = key_out.len;
                            try JB.append(&key_out, &key, key_ty, true, jsonb_result, session);
                            const rendered = key_out.bytes[key_start..key_out.len];
                            for (keys[0..key_count]) |span| {
                                if (session.control) |control| try control.checkpoint();
                                if (types.same(key_out.bytes[span[0]..][0..span[1]], rendered)) {
                                    // json_unique_check's message names the
                                    // key (a json result; jsonb's does not).
                                    if (session.report) |r| {
                                        if (jsonb_result) {
                                            _ = r.begin(error.DuplicateJsonObjectKeyValue).message("duplicate JSON object key value", .{});
                                        } else _ = r.begin(error.DuplicateJsonObjectKeyValue).message("duplicate JSON object key value: {s}", .{rendered});
                                    }
                                    return error.DuplicateJsonObjectKeyValue;
                                }
                            }
                            if (key_count == keys.len) return error.ProgramLimitExceeded;
                            keys[key_count] = .{ key_start, rendered.len };
                            key_count += 1;
                        }
                        if (absent and value_cell == .null_value) continue;
                        if (!first) try out.append(", ");
                        first = false;
                        try JB.append(out, &key, key_ty, true, jsonb_result, session);
                        try out.append(" : ");
                        try JB.append(out, &value_cell, node(ctx, value_id).ty, false, jsonb_result, session);
                    }
                    try out.byte('}');
                },
                else => {
                    try out.byte('[');
                    var first = true;
                    var item = n.b;
                    while (item != none) : (item = node(ctx, item).next) {
                        const value_cell = try heldEval(ctx, item, result, evaluating);
                        if (absent and value_cell == .null_value) continue;
                        if (!first) try out.append(", ");
                        first = false;
                        try JB.append(out, &value_cell, node(ctx, item).ty, false, jsonb_result, session);
                    }
                    try out.byte(']');
                },
            }
            return true;
        }

        /// A path text that is no jsonpath: jsonpath_in's error.
        fn pathFailure(session: *const value.Session, err: Error, text: []const u8) Error {
            if (session.report) |report| if (report.describes(err)) return err;
            _ = Io.parse(.jsonpath, -1, text, session) catch |reported| return reported;
            return err;
        }

        /// The PASSING values of date / time types (JsonItemFromDatum:
        /// datetime items of zone 0), at most `capacity` of them.
        const TypedVars = struct {
            const capacity = 8;
            items: [capacity]JP.TypedVar = undefined,
            names: [capacity][64]u8 = undefined,
            len: usize = 0,

            fn fill(self: *TypedVars, ctx: *const E.Context, first: u16) Error![]const JP.TypedVar {
                var member = first;
                while (member != none and self.len < capacity) : (member = node(ctx, member).next) {
                    const n = node(ctx, member);
                    if (n.func != .json_table_passing) continue;
                    const kind: formats.DatetimeKind = switch (node(ctx, n.b).ty) {
                        .date => .date,
                        .time => .time,
                        .timetz => .timetz,
                        .timestamp => .timestamp,
                        .timestamptz => .timestamptz,
                        else => continue,
                    };
                    const cell = try E.eval(ctx, n.b);
                    const dt: JP.Datetime = switch (cell) {
                        .date => |days| .{ .kind = kind, .value = days },
                        .time => |us| .{ .kind = kind, .value = us },
                        .timetz => |zoned| .{ .kind = kind, .value = zoned.us, .tz = zoned.zone },
                        .timestamp, .timestamptz => |us| .{ .kind = kind, .value = us },
                        else => continue,
                    };
                    self.items[self.len] = .{ .name = try identifier(ctx, n.name, &self.names[self.len]), .dt = dt };
                    self.len += 1;
                }
                return self.items[0..self.len];
            }
        };

        /// PASSING values (json_table_passing nodes from `first`) as a
        /// jsonb object (to_jsonb of each value), or NULL without any.
        fn passingObject(ctx: *const E.Context, first: u16) Error!V.Cell {
            // Long values make a long object (Io.Growing, value-heap lane).
            var result: Io.Growing = undefined;
            result.init(ctx.session);
            var evaluating = false;
            const built = passingInto(ctx, first, &result, &evaluating) catch |err| {
                if (evaluating) {
                    result.discard();
                    return err;
                }
                return result.failure(err);
            };
            if (!built) {
                result.discard();
                return .null_value;
            }
            return result.finishJsonb(ctx.session);
        }

        fn passingInto(ctx: *const E.Context, first: u16, result: *Io.Growing, evaluating: *bool) Error!bool {
            var member = first;
            var any_passing = false;
            const out = &result.out;
            try out.byte('{');
            while (member != none) : (member = node(ctx, member).next) {
                const n = node(ctx, member);
                if (n.func != .json_table_passing) continue;
                if (any_passing) try out.append(", ");
                any_passing = true;
                var name_buffer: [64]u8 = undefined;
                try json_build.escaped(out, try identifier(ctx, n.name, &name_buffer));
                try out.append(": ");
                const passed = try heldEval(ctx, n.b, result, evaluating);
                try JB.append(out, &passed, node(ctx, n.b).ty, false, true, ctx.session);
            }
            try out.byte('}');
            return any_passing;
        }

        /// JSON_EXISTS / JSON_VALUE / JSON_QUERY (ExecEvalJsonExprPath):
        /// the column rules of JSON_TABLE over the context item; a NULL
        /// context item or path is NULL.
        pub fn queryFunction(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            const document = try E.eval(ctx, n.a);
            const column = node(ctx, n.c);
            if (document == .null_value) {
                // The path is still evaluated (its errors surface).
                _ = try E.eval(ctx, column.a);
                if (n.nominal == 0) return .null_value;
                // A NULL result still becomes a value of the RETURNING
                // domain (its NOT NULL failing goes to ON ERROR).
                var none_state: TableState = .{ .ctx = ctx, .table = n, .names = &.{}, .tys = &.{}, .typmods = &.{}, .vars = null, .sink = undefined, .error_on_error = false };
                return domainValue(&none_state, column, .null_value, .{ .ty = n.ty, .typmod = n.typmod, .domain = n.nominal });
            }
            const vars_cell = try passingObject(ctx, n.b);
            const vars: ?[]const u8 = if (vars_cell == .jsonb) vars_cell.jsonb.slice() else null;
            const path_cell = try E.eval(ctx, column.a);
            if (path_cell == .null_value) return .null_value;
            const Sinkless = struct {
                fn row(_: *anyopaque, _: []const V.Cell) Error!void {}
            };
            var unused: u8 = 0;
            var state: TableState = .{ .ctx = ctx, .table = n, .names = &.{}, .tys = &.{}, .typmods = &.{}, .vars = vars, .sink = .{ .context = &unused, .row = Sinkless.row }, .error_on_error = false };
            var typed: TypedVars = .{};
            state.typed_vars = try typed.fill(ctx, n.b);
            var name_buffer: [64]u8 = undefined;
            const name = try identifier(ctx, column.name, &name_buffer);
            return columnValue(&state, column, .{ .bytes = document.jsonb.slice(), .at = 0 }, 0, name, .{ .ty = n.ty, .typmod = n.typmod, .domain = n.nominal });
        }

        /// A column's (JSON_TABLE) or JSON_VALUE / JSON_QUERY / JSON_EXISTS
        /// result type: the value type and typmod, and the domain (0: none).
        const Target = struct { ty: types.Type, typmod: i32, domain: u32 = 0 };

        /// The ON ERROR behavior in effect (ERROR when the table's ERROR ON
        /// ERROR is, else FALSE for EXISTS and NULL otherwise).
        fn onError(state: *const TableState, spec: *const ast.JsonTableColumn) ast.JsonTableColumn.Behavior {
            if (spec.on_error != .unspecified) return spec.on_error;
            return if (state.error_on_error) .error_value else if (spec.kind == .exists) .false_value else .null_value;
        }

        /// A column's value (ExecEvalJsonExprPath with
        /// ExecEvalJsonCoercionFinish): the path's value coerced to the
        /// target type, its domain included; a soft failure takes the ON
        /// ERROR behavior, and an ON EMPTY / ON ERROR value that cannot be
        /// coerced is 42804 "could not coerce ... expression (...) to the
        /// RETURNING type" with the coercion's message as DETAIL (raised as
        /// is when ON ERROR is ERROR).
        fn columnValue(state: *TableState, n: *const ast.Node, item: JP.Item, ordinal: i64, name: []const u8, target: Target) Error!V.Cell {
            const spec = ast.JsonTableColumn.decode(n.integer);
            if (spec.kind == .ordinality) return .{ .integer = ordinal };
            const on_error = onError(state, &spec);
            state.path_failed = false;
            state.coercing = false;
            const produced = columnResult(state, n, &spec, item, name, target.ty, target.typmod) catch |err| {
                // A RETURNING type's input syntax error (jsonpath's 42601)
                // is a soft error like any input failure (round 11 json).
                const input_syntax = err == error.Syntax and !state.path_failed;
                if (!catchable(err) and !input_syntax) return err;
                // Division by zero is soft only inside the path (a domain
                // CHECK expression raises it hard, round 11 json).
                if (state.coercing and err == error.DivisionByZero) return err;
                if (on_error == .error_value) {
                    // The target typmod's own message (char(n) lengths,
                    // numeric precision).
                    if (state.ctx.session.report) |report| if (!report.describes(err)) messages.describeTypmod(report, err, target.ty, target.typmod, 0);
                    return err;
                }
                forget(state.ctx, err);
                return coercedBehavior(state, n.c, on_error, true, false, target);
            };
            if (produced) |cell| return domainValue(state, n, cell, target);
            // Empty: ON EMPTY (NULL by default); ERROR ON EMPTY raises
            // whatever ON ERROR says (PostgreSQL 18).
            const on_empty = if (spec.on_empty == .unspecified) ast.JsonTableColumn.Behavior.null_value else spec.on_empty;
            if (on_empty == .error_value) {
                if (state.ctx.session.report) |report| {
                    if (state.table.func == .json_query_function) {
                        _ = report.begin(error.NoSqlJsonItem).message("no SQL/JSON item found for specified path", .{});
                    } else _ = report.begin(error.NoSqlJsonItem).message("no SQL/JSON item found for specified path of column \"{s}\"", .{name});
                }
                return error.NoSqlJsonItem;
            }
            return coercedBehavior(state, n.b, on_empty, false, on_error == .error_value, target);
        }

        /// A produced value through the target domain's constraints.
        fn domainValue(state: *TableState, n: *const ast.Node, cell: V.Cell, target: Target) Error!V.Cell {
            value.checkDomain(state.ctx.session, target.domain, &cell) catch |err| {
                const spec = ast.JsonTableColumn.decode(n.integer);
                const on_error = onError(state, &spec);
                if (messages.softInputState(err) == null or on_error == .error_value) return err;
                forget(state.ctx, err);
                return coercedBehavior(state, n.c, on_error, true, false, target);
            };
            return cell;
        }

        fn forget(ctx: *const E.Context, err: Error) void {
            if (ctx.session.report) |report| if (report.describes(err)) report.reset();
        }

        /// An ON EMPTY / ON ERROR behavior's value coerced to the target
        /// type and domain.
        fn coercedBehavior(state: *TableState, default_id: u16, kind: ast.JsonTableColumn.Behavior, on_error: bool, raw: bool, target: Target) Error!V.Cell {
            const produced = behavior(state, default_id, kind, target.ty, target.typmod) catch |err| return coercionFailure(state.ctx, err, kind, on_error, raw);
            const cell = if (kind == .default_value) try defaultTypmod(state.ctx, produced, target) else produced;
            value.checkDomain(state.ctx.session, target.domain, &cell) catch |err| return coercionFailure(state.ctx, err, kind, on_error, raw);
            return cell;
        }

        /// A DEFAULT value coerced to the target typmod (transformJsonBehavior
        /// coerces it even when the base type matches): an over-long or
        /// overflowing value is the length coercion's own error, raised as
        /// is (it is part of the DEFAULT expression, not the ON EMPTY / ON
        /// ERROR coercion).
        fn defaultTypmod(ctx: *const E.Context, cell: V.Cell, target: Target) Error!V.Cell {
            if (target.typmod < 0 or cell == .null_value) return cell;
            return Io.applyTypmod(cell, target.ty, target.typmod) catch |err| {
                if (ctx.session.report) |report| if (!report.describes(err)) messages.describeTypmod(report, err, target.ty, target.typmod, if (cell == .bits) cell.bits.len else 0);
                return err;
            };
        }

        noinline fn coercionFailure(ctx: *const E.Context, err: Error, kind: ast.JsonTableColumn.Behavior, on_error: bool, raw: bool) Error {
            if (raw or kind == .error_value or err == error.NoSqlJsonItem or messages.softInputState(err) == null) return err;
            const report = ctx.session.report orelse return err;
            var detail: [256]u8 = undefined;
            const original = if (report.describes(err)) report.text(.message) else @errorName(err);
            const length = @min(original.len, detail.len);
            @memcpy(detail[0..length], original[0..length]);
            report.reset();
            const behavior_name = switch (kind) {
                .null_value => "NULL",
                .default_value => "DEFAULT",
                .empty_array => "EMPTY ARRAY",
                .empty_object => "EMPTY OBJECT",
                .true_value => "TRUE",
                .false_value => "FALSE",
                .unknown => "UNKNOWN",
                else => "ERROR",
            };
            _ = report.begin(error.TypeMismatch).message("could not coerce {s} expression ({s}) to the RETURNING type", .{ if (on_error) "ON ERROR" else "ON EMPTY", behavior_name }).detail("{s}", .{detail[0..length]});
            return error.TypeMismatch;
        }

        fn behavior(state: *TableState, default_id: u16, kind: ast.JsonTableColumn.Behavior, ty: types.Type, typmod: i32) Error!V.Cell {
            return switch (kind) {
                .unspecified, .null_value, .unknown => .null_value,
                .error_value => error.NoSqlJsonItem,
                // A jsonb DEFAULT coerces at run time (json_populate_type).
                .default_value => blk: {
                    const cell = try E.eval(state.ctx, default_id);
                    if (cell == .jsonb and ty != .jsonb and ty != .json) break :blk Sets.populateType(state.ctx, cell.jsonb.slice(), 0, ty, typmod);
                    break :blk cell;
                },
                .empty_array => populated(state.ctx, "[]", ty, typmod),
                .empty_object => populated(state.ctx, "{}", ty, typmod),
                .true_value, .false_value => booleanValue(kind == .true_value, ty, typmod, state.ctx.session),
            };
        }

        /// The json_populate_type rules (arrays and composite types).
        fn populates(ty: types.Type, typmod: i32) bool {
            return types.isArray(ty) or (ty == .record and typmod > 0);
        }

        /// An EMPTY ARRAY / EMPTY OBJECT value of the RETURNING type: its
        /// JSON through json_populate_type (an array needs a JSON array),
        /// else through the type's input.
        fn populated(ctx: *const E.Context, text: []const u8, ty: types.Type, typmod: i32) Error!V.Cell {
            if (!populates(ty, typmod)) return convertText(text, ty, typmod, ctx.session);
            const document = try Io.parse(.jsonb, -1, text, ctx.session);
            return Sets.populateType(ctx, document.jsonb.slice(), 0, ty, typmod);
        }

        fn booleanValue(truth: bool, ty: types.Type, typmod: i32, session: *const value.Session) Error!V.Cell {
            if (ty == .boolean) return .{ .boolean = truth };
            // bool has a cast to int4 only; int2 / int8 read "true" /
            // "false" by I/O conversion and fail (coerceJsonExprOutput).
            if (ty == .int4) return .{ .integer = @intFromBool(truth) };
            return convertText(if (truth) "true" else "false", ty, typmod, session);
        }

        /// A JSON text or scalar text through the column type's input.
        fn convertText(text: []const u8, ty: types.Type, typmod: i32, session: *const value.Session) Error!V.Cell {
            return Io.parse(ty, typmod, text, session) catch |err| {
                // The input function's own message ("invalid input syntax
                // for type integer: ...", char(n) lengths).
                if (session.report) |report| if (!report.describes(err)) {
                    messages.describeTypmod(report, err, ty, typmod, text.len);
                    if (!report.describes(err)) messages.describeInput(report, err, ty, text);
                };
                return err;
            };
        }

        /// `dt`: the first item's datetime value (a datetime item).
        const ItemCollect = struct { out: *J.Buffer, count: usize = 0, dt: JP.Datetime = .{} };

        fn itemEmit(raw: ?*anyopaque, item: JP.Item) Error!bool {
            const state: *ItemCollect = @ptrCast(@alignCast(raw.?));
            if (state.count == 0) state.dt = item.dt;
            state.count += 1;
            try state.out.append(item.bytes[item.at..][0..jsonb.sizeAt(item.bytes, item.at)]);
            return false;
        }

        /// The column's value, or null when its path found nothing.
        fn columnResult(state: *TableState, n: *const ast.Node, spec: *const ast.JsonTableColumn, item: JP.Item, name: []const u8, ty: types.Type, typmod: i32) Error!?V.Cell {
            const session = state.ctx.session;
            var path_cell: V.Cell = .null_value;
            var default_path: [80]u8 = undefined;
            var path_text: []const u8 = undefined;
            if (n.a != none) {
                path_cell = try E.eval(state.ctx, n.a);
                path_text = path_cell.text.slice();
            } else {
                // PATH defaults to $."name".
                var out: json_build.Out = .{ .bytes = &default_path };
                try out.append("$.");
                try json_build.escaped(&out, name);
                path_text = out.slice();
            }
            var path: JP.P = undefined;
            path.parse(path_text, session.control) catch |err| {
                state.path_failed = true;
                return pathFailure(session, err, path_text);
            };
            var context: JP.Context = undefined;
            try JP.initItem(&context, &path, item, state.vars, session.control, session);
            context.typed_vars = state.typed_vars;
            defer JP.done(&context);
            if (spec.kind == .exists) {
                var probe: J.Buffer = .{};
                var found: ItemCollect = .{ .out = &probe };
                const sink: JP.Sink = .{ .context = &found, .emit = existsEmit };
                _ = try JP.run(&context, &sink);
                return try booleanValue(found.count != 0, ty, typmod, session);
            }
            // Found items and their text may outgrow a cell (value-heap lane).
            var claim: Io.TopClaim = .{};
            defer claim.release();
            var collected = claimedBuffer(&claim, session, 3);
            var text_claim: Io.TopClaim = .{};
            defer text_claim.release();
            const text_memory = text_claim.take(session, 2);
            const header = try J.beginContainer(&collected, false);
            var state_items: ItemCollect = .{ .out = &collected };
            const sink: JP.Sink = .{ .context = &state_items, .emit = itemEmit };
            _ = try JP.run(&context, &sink);
            state.coercing = true;
            const count = state_items.count;
            if (count == 0) return null;
            try J.endContainer(&collected, header, count);
            // A composite type reads as JSON_QUERY does (transformJsonTableColumn).
            // An array type too (isCompositeType in parse_jsontable.c).
            const formatted = spec.format_json or spec.wrapper != .unspecified or spec.quotes != .unspecified or ty == .json or ty == .jsonb or (ty == .record and typmod > 0) or
                (state.table.func != .json_query_function and types.isArray(ty));
            // The first item (after a narrow or a wide container header).
            var items = jsonb.Members.init(collected.written(), 0);
            const first = items.next().?.value;
            // JSON_VALUE RETURNING json / jsonb: still one scalar item, and
            // a JSON null is NULL (JsonPathValue).
            if (formatted and state.table.func == .json_query_function and state.table.integer == 1) {
                if (count > 1) return singleItemFailure(state, error.MoreThanOneSqlJsonItem, name, true);
                switch (@as(jsonb.Tag, @enumFromInt(collected.written()[first]))) {
                    .null_value => return .null_value,
                    .array, .object => return singleItemFailure(state, error.SqlJsonScalarRequired, name, true),
                    else => {},
                }
            }
            if (!formatted) {
                // JSON_VALUE: one scalar item.
                if (count > 1) return singleItemFailure(state, error.MoreThanOneSqlJsonItem, name, true);
                const bytes = collected.written();
                switch (@as(jsonb.Tag, @enumFromInt(bytes[first]))) {
                    .null_value => return .null_value,
                    .array, .object => return singleItemFailure(state, error.SqlJsonScalarRequired, name, true),
                    // ExecGetJsonValueItemString: a datetime item's text is
                    // its type's output (the session's DateStyle and zone).
                    .string => if (state_items.dt.kind) |kind| {
                        const dt = state_items.dt;
                        const cell: V.Cell = switch (kind) {
                            .date => .{ .date = @intCast(dt.value) },
                            .time => .{ .time = dt.value },
                            .timetz => .{ .timetz = .{ .us = dt.value, .zone = dt.tz } },
                            .timestamp => .{ .timestamp = dt.value },
                            .timestamptz => .{ .timestamptz = dt.value },
                        };
                        var shown: [Io.format_bytes]u8 = undefined;
                        return try convertText(try Io.format(&cell, false, session, &shown), ty, typmod, session);
                    } else return try convertText(jsonb.stringAt(bytes, first), ty, typmod, session),
                    // A boolean converts through its output text (boolout).
                    // A domain reads it through json_populate_type (its
                    // JSON text: true / false).
                    .true_value, .false_value => {
                        const truth = bytes[first] == @intFromEnum(jsonb.Tag.true_value);
                        if (n.nominal != 0) return try convertText(if (truth) "true" else "false", ty, typmod, session);
                        return try convertText(if (truth) "t" else "f", ty, typmod, session);
                    },
                    else => {
                        var text: V.Text = .{};
                        return try convertText(try renderOf(bytes, first, text_memory, &text), ty, typmod, session);
                    },
                }
            }
            // JSON_QUERY: the item, all items wrapped in an array, or 22034.
            const wrap = state_wrap: {
                break :state_wrap switch (spec.wrapper) {
                    .unconditional => true,
                    .conditional => count > 1,
                    else => false,
                };
            };
            if (!wrap and count > 1) return singleItemFailure(state, error.MoreThanOneSqlJsonItem, name, false);
            var canonical: J.Buffer = .{};
            const result = if (wrap) try canonicalOf(&collected, &canonical, session.control) else collected.written()[first..];
            // OMIT QUOTES: a string's text goes through the type's input.
            if (spec.quotes == .omit and result[0] == @intFromEnum(jsonb.Tag.string)) return try convertText(jsonb.stringAt(result, 0), ty, typmod, session);
            if (ty == .jsonb) return try jsonbResult(result, session);
            if (populates(ty, typmod)) return try Sets.populateType(state.ctx, result, 0, ty, typmod);
            var text: V.Text = .{};
            return try convertText(try renderOf(result, 0, text_memory, &text), ty, typmod, session);
        }

        /// ExecEvalJsonExprPath's errors for a path that found more than
        /// one item (or a non-scalar for JSON_VALUE).
        noinline fn singleItemFailure(state: *const TableState, err: Error, name: []const u8, scalar: bool) Error {
            const report = state.ctx.session.report orelse return err;
            const column = state.table.func != .json_query_function;
            if (scalar) {
                if (column) {
                    _ = report.begin(err).message("JSON path expression for column \"{s}\" must return single scalar item", .{name});
                } else _ = report.begin(err).message("JSON path expression in JSON_VALUE must return single scalar item", .{});
                return err;
            }
            if (column) {
                _ = report.begin(err).message("JSON path expression for column \"{s}\" must return single item when no wrapper is requested", .{name})
                    .hint("Use the WITH WRAPPER clause to wrap SQL/JSON items into an array.", .{});
            } else _ = report.begin(err).message("JSON path expression in JSON_QUERY must return single item when no wrapper is requested", .{})
                .hint("Use the WITH WRAPPER clause to wrap SQL/JSON items into an array.", .{});
            return err;
        }

        fn existsEmit(raw: ?*anyopaque, _: JP.Item) Error!bool {
            const state: *ItemCollect = @ptrCast(@alignCast(raw.?));
            state.count += 1;
            return true;
        }
    };
}
