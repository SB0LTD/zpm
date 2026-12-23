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
const types = @import("types.sig");
const ast = @import("ast.sig");
const value = @import("value.sig");
const jsonb = @import("jsonb.sig");
const json_build = @import("json_build.sig");
const jsonpath = @import("jsonpath.sig");
const Error = types.Error;
const none = ast.none;

pub fn JsonEval(comptime config: types.Config, comptime E: type) type {
    const V = types.Values(config);
    const A = V.Arrays;
    const Io = value.Io(config);
    const J = Io.Documents;
    const JB = json_build.JsonBuild(config);
    const JP = jsonpath.Engine(config);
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
                    if (scalarRoot(target)) return error.InvalidParameterValue;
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
                        if (err != error.TextCapacity) return err;
                        return setPathOutOfLine(ctx, target, path[0..@min(path_len, path.len)], path_len, op, new_value);
                    };
                    return jsonbCell(&out);
                },
                .jsonb_set_lax => {
                    // Not strict: target, path or create NULL give NULL; a
                    // NULL treatment is 22023; a NULL value follows it.
                    const create_null = args.count > 3 and args.cells[3] == .null_value;
                    if (args.cells[0] == .null_value or args.cells[1] == .null_value or create_null) return .null_value;
                    if (args.count > 4 and args.cells[4] == .null_value) return error.InvalidParameterValue;
                    const target = args.cells[0].jsonb.slice();
                    var path: [J.max_path]?[]const u8 = undefined;
                    const path_len = try textArray(&args.cells[1], &path, true);
                    if (scalarRoot(target)) return error.InvalidParameterValue;
                    const create = args.count < 4 or args.cells[3].boolean;
                    var op: J.PathOp = if (create) .create else .replace;
                    var new_value: []const u8 = "";
                    const json_null = [1]u8{@intFromEnum(jsonb.Tag.null_value)};
                    if (args.cells[2] != .null_value) {
                        new_value = args.cells[2].jsonb.slice();
                    } else {
                        const treatment: []const u8 = if (args.count > 4) args.cells[4].text.slice() else "use_json_null";
                        if (types.same(treatment, "raise_exception")) return error.NullValueNotAllowed;
                        if (types.same(treatment, "return_target")) return args.cells[0];
                        if (types.same(treatment, "use_json_null")) {
                            new_value = &json_null;
                        } else if (types.same(treatment, "delete_key")) {
                            op = .delete;
                        } else return error.InvalidParameterValue;
                    }
                    if (op != .delete and jsonb.countAt(target, 0) == 0 and !create) return args.cells[0];
                    if (op == .delete and jsonb.countAt(target, 0) == 0) return args.cells[0];
                    if (path_len == 0) return args.cells[0];
                    var out: J.Buffer = .{};
                    J.setPath(target, path[0..@min(path_len, path.len)], path_len, op, new_value, &out, control) catch |err| {
                        if (err != error.TextCapacity) return err;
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
                    switch (args.cells[1]) {
                        .integer => |index| try J.deleteIndex(target, index, &out, control),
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
            out: *J.Buffer,
            count: usize = 0,
            first_tag: jsonb.Tag = .null_value,
        };

        fn collectEmit(raw: ?*anyopaque, item: JP.Item) Error!bool {
            const state: *Collect = @ptrCast(@alignCast(raw.?));
            state.count += 1;
            switch (state.mode) {
                .exists => return true,
                .match => {
                    if (state.count == 1) state.first_tag = JP.tagOf(item);
                    return state.count > 1;
                },
                .array, .first => {
                    try state.out.append(item.bytes[item.at..][0..jsonb.sizeAt(item.bytes, item.at)]);
                    return state.mode == .first;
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
                    .null_value => return error.NullValueNotAllowed,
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
                if (err != error.TextCapacity) return err;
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
            /// The row being built (JSON_TABLE only), one cell per column.
            cells: []V.Cell = &.{},
            ordinal: i64 = 0,
            rows: usize = 0,
            depth: usize = 0,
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
        fn levelRow(state: *TableState, first: u16, base: usize, item: JP.Item, ordinal: i64) Error!void {
            var column = base;
            var member = first;
            var nested = false;
            while (member != none) : (member = node(state.ctx, member).next) {
                const n = node(state.ctx, member);
                if (n.func == .json_table_column) {
                    state.cells[column] = try columnValue(state, n, item, ordinal, state.names[column].slice(), state.tys[column], state.typmods[column]);
                    column += 1;
                } else if (n.func == .json_table_nested) {
                    const width = levelWidth(state.ctx, n.b);
                    @memset(state.cells[column..][0..width], .null_value);
                    column += width;
                    nested = true;
                }
            }
            if (!nested) return state.sink.row(state.sink.context, state.cells);
            var emitted = false;
            column = base;
            member = first;
            while (member != none) : (member = node(state.ctx, member).next) {
                const n = node(state.ctx, member);
                if (n.func == .json_table_column) {
                    column += 1;
                } else if (n.func == .json_table_nested) {
                    const width = levelWidth(state.ctx, n.b);
                    if (try nestedRows(state, n, item, column)) emitted = true;
                    @memset(state.cells[column..][0..width], .null_value);
                    column += width;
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
            try path.parse(path_cell.text.slice(), control);
            var evaluation: JP.Context = undefined;
            var counting: TableState = state.*;
            counting.rows = 0;
            {
                try JP.initItem(&evaluation, &path, item, state.vars, control, ctx.session);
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
            try path.parse(path_cell.text.slice(), control);
            var cells: [config.columns]V.Cell = undefined;
            var state: TableState = .{ .ctx = ctx, .table = table, .names = names, .tys = tys, .typmods = typmods, .vars = vars, .sink = sink, .error_on_error = table.integer & 1 != 0, .cells = cells[0..names.len] };
            {
                var counting: JP.Context = undefined;
                try JP.init(&counting, &path, document.jsonb.slice(), vars, control, ctx.session);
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
            // RETURNING varchar(n) / char(n): an over-long result is 22001.
            return Io.applyTypmod(try Io.cast(cell, .text, n.ty, -1, session), n.ty, n.typmod);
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
                            const bytes = if (argument == .bpchar) argument.bpchar.slice() else argument.text.slice();
                            if (ty != .json) try J.validateJsonControlled(bytes, session.control);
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
                    var item = n.b;
                    while (item != none) {
                        const key_id = item;
                        const value_id = node(ctx, key_id).next;
                        const key = try heldEval(ctx, key_id, result, evaluating);
                        if (key == .null_value) return error.NullValueNotAllowed;
                        const value_cell = try heldEval(ctx, value_id, result, evaluating);
                        item = node(ctx, value_id).next;
                        const key_ty = node(ctx, key_id).ty;
                        if (unique) {
                            const key_start = key_out.len;
                            try JB.append(&key_out, &key, key_ty, true, jsonb_result, session);
                            const rendered = key_out.bytes[key_start..key_out.len];
                            for (keys[0..key_count]) |span| {
                                if (session.control) |control| try control.checkpoint();
                                if (types.same(key_out.bytes[span[0]..][0..span[1]], rendered)) return error.DuplicateJsonObjectKeyValue;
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
                return .null_value;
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
            var name_buffer: [64]u8 = undefined;
            const name = try identifier(ctx, column.name, &name_buffer);
            return columnValue(&state, column, .{ .bytes = document.jsonb.slice(), .at = 0 }, 0, name, n.ty, n.typmod);
        }

        fn columnValue(state: *TableState, n: *const ast.Node, item: JP.Item, ordinal: i64, name: []const u8, ty: types.Type, typmod: i32) Error!V.Cell {
            const spec = ast.JsonTableColumn.decode(n.integer);
            if (spec.kind == .ordinality) return .{ .integer = ordinal };
            var on_error = spec.on_error;
            if (on_error == .unspecified) on_error = if (state.error_on_error) .error_value else if (spec.kind == .exists) .false_value else .null_value;
            const produced = columnResult(state, n, &spec, item, name, ty, typmod) catch |err| {
                if (!catchable(err) or on_error == .error_value) return err;
                return behavior(state, n.c, on_error, ty, typmod);
            };
            if (produced) |cell| return cell;
            // Empty: ON EMPTY (NULL by default); its ERROR is itself handled
            // by ON ERROR unless that is ERROR (ExecEvalJsonExprPath).
            const on_empty = if (spec.on_empty == .unspecified) ast.JsonTableColumn.Behavior.null_value else spec.on_empty;
            // ERROR ON EMPTY raises whatever ON ERROR says (PostgreSQL 18).
            if (on_empty == .error_value) return error.NoSqlJsonItem;
            return behavior(state, n.b, on_empty, ty, typmod);
        }

        fn behavior(state: *TableState, default_id: u16, kind: ast.JsonTableColumn.Behavior, ty: types.Type, typmod: i32) Error!V.Cell {
            return switch (kind) {
                .unspecified, .null_value, .unknown => .null_value,
                .error_value => error.NoSqlJsonItem,
                .default_value => E.eval(state.ctx, default_id),
                .empty_array => convertText("[]", ty, typmod, state.ctx.session),
                .empty_object => convertText("{}", ty, typmod, state.ctx.session),
                .true_value, .false_value => booleanValue(kind == .true_value, ty, typmod, state.ctx.session),
            };
        }

        fn booleanValue(truth: bool, ty: types.Type, typmod: i32, session: *const value.Session) Error!V.Cell {
            if (ty == .boolean) return .{ .boolean = truth };
            if (value.integral(ty)) return .{ .integer = @intFromBool(truth) };
            return convertText(if (truth) "true" else "false", ty, typmod, session);
        }

        /// A JSON text or scalar text through the column type's input.
        fn convertText(text: []const u8, ty: types.Type, typmod: i32, session: *const value.Session) Error!V.Cell {
            return Io.parse(ty, typmod, text, session);
        }

        const ItemCollect = struct { out: *J.Buffer, count: usize = 0 };

        fn itemEmit(raw: ?*anyopaque, item: JP.Item) Error!bool {
            const state: *ItemCollect = @ptrCast(@alignCast(raw.?));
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
            try path.parse(path_text, session.control);
            var context: JP.Context = undefined;
            try JP.initItem(&context, &path, item, state.vars, session.control, session);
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
            const count = state_items.count;
            if (count == 0) return null;
            try J.endContainer(&collected, header, count);
            const formatted = spec.format_json or spec.wrapper != .unspecified or spec.quotes != .unspecified or ty == .json or ty == .jsonb;
            // The first item (after a narrow or a wide container header).
            var items = jsonb.Members.init(collected.written(), 0);
            const first = items.next().?.value;
            if (!formatted) {
                // JSON_VALUE: one scalar item.
                if (count > 1) return error.MoreThanOneSqlJsonItem;
                const bytes = collected.written();
                switch (@as(jsonb.Tag, @enumFromInt(bytes[first]))) {
                    .null_value => return .null_value,
                    .array, .object => return error.SqlJsonScalarRequired,
                    .string => return try convertText(jsonb.stringAt(bytes, first), ty, typmod, session),
                    // A boolean converts through its output text (boolout).
                    .true_value, .false_value => return try convertText(if (bytes[first] == @intFromEnum(jsonb.Tag.true_value)) "t" else "f", ty, typmod, session),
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
            if (!wrap and count > 1) return error.MoreThanOneSqlJsonItem;
            var canonical: J.Buffer = .{};
            const result = if (wrap) try canonicalOf(&collected, &canonical, session.control) else collected.written()[first..];
            // OMIT QUOTES: a string's text goes through the type's input.
            if (spec.quotes == .omit and result[0] == @intFromEnum(jsonb.Tag.string)) return try convertText(jsonb.stringAt(result, 0), ty, typmod, session);
            if (ty == .jsonb) return try jsonbResult(result, session);
            var text: V.Text = .{};
            return try convertText(try renderOf(result, 0, text_memory, &text), ty, typmod, session);
        }

        fn existsEmit(raw: ?*anyopaque, _: JP.Item) Error!bool {
            const state: *ItemCollect = @ptrCast(@alignCast(raw.?));
            state.count += 1;
            return true;
        }
    };
}
