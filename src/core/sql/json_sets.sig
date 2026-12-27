//! JSON set-returning functions and string_to_table (B11 wave 7, functions
//! lane; production-readiness finding U-13), after jsonfuncs.c:
//!
//!   json[b]_array_elements[_text], json[b]_each[_text],
//!   json[b]_object_keys, json[b]_to_record[set] (column definition list),
//!   json[b]_populate_record[set] (a composite type's columns) and
//!   string_to_table(text, text [, text]).
//!
//! They run in FROM (Series.json_set: one plan column per output column,
//! implicitly LATERAL, WITH ORDINALITY) and, the set-returning ones, in a
//! select list (ProjectSet; key/value pairs as anonymous records). A call
//! node's `func` is json_set_call and its `integer` the SetFn. Rows are
//! produced one at a time into the caller's sink: nothing is buffered here
//! beyond one row, and every row passes a work checkpoint.
const std = @import("std");
const types = @import("types.sig");
const ast = @import("ast.sig");
const value_module = @import("value.sig");
const jsonb = @import("jsonb.sig");
const strings = @import("functions_string.sig");
const catalog_objects = @import("catalog_objects.sig");
const messages = @import("messages.sig");
const Error = types.Error;
const none = ast.none;

pub const SetFn = enum(u8) {
    jsonb_array_elements, jsonb_array_elements_text, json_array_elements, json_array_elements_text,
    jsonb_each, jsonb_each_text, json_each, json_each_text,
    jsonb_object_keys, json_object_keys,
    jsonb_to_record, jsonb_to_recordset, json_to_record, json_to_recordset,
    jsonb_populate_record, jsonb_populate_recordset, json_populate_record, json_populate_recordset,
    string_to_table,
    /// jsonb_populate_record_valid(anyelement, jsonb) -> boolean: whether
    /// populate_record succeeds, its field errors caught softly.
    jsonb_populate_record_valid,
    /// pg_get_keywords() in a select list (in FROM: Series.keywords).
    pg_get_keywords,
    _,
};

const names = [_][]const u8{
    "jsonb_array_elements", "jsonb_array_elements_text", "json_array_elements", "json_array_elements_text",
    "jsonb_each",           "jsonb_each_text",           "json_each",           "json_each_text",
    "jsonb_object_keys",    "json_object_keys",
    "jsonb_to_record",      "jsonb_to_recordset",        "json_to_record",      "json_to_recordset",
    "jsonb_populate_record", "jsonb_populate_recordset", "json_populate_record", "json_populate_recordset",
    "string_to_table",
    "jsonb_populate_record_valid",
    "pg_get_keywords",
};

pub fn lookup(name: []const u8) ?SetFn {
    for (names, 0..) |known, index| if (types.same(name, known)) return @enumFromInt(index);
    return null;
}

/// lookup over an unnormalized (unquoted) name (the parser's check).
pub fn lookupKeyword(name: []const u8) bool {
    for (names) |known| if (types.keyword(name, known)) return true;
    return false;
}

pub fn nameOf(f: SetFn) []const u8 {
    const index = @intFromEnum(f);
    return if (index < names.len) names[index] else "?";
}

pub fn of(n: *const ast.Node) SetFn {
    return @enumFromInt(@as(u8, @truncate(@as(u64, @bitCast(n.integer)))));
}

/// Output columns: `value` (OUT value), `key_value` (OUT key, OUT value),
/// `named` (one column named after the function or the alias), `coldef`
/// (a column definition list), `composite` (the base argument's type),
/// `keywords` (pg_get_keywords' OUT parameters).
pub const Shape = enum { value, key_value, named, coldef, composite, keywords };

/// pg_get_keywords' OUT parameters.
pub const keyword_fields = [_]struct { name: []const u8, ty: ast.Type }{
    .{ .name = "word", .ty = .text },        .{ .name = "catcode", .ty = .pg_internal_char },
    .{ .name = "barelabel", .ty = .boolean }, .{ .name = "catdesc", .ty = .text },
    .{ .name = "baredesc", .ty = .text },
};

pub fn shape(f: SetFn) Shape {
    return switch (f) {
        .jsonb_array_elements, .jsonb_array_elements_text, .json_array_elements, .json_array_elements_text => .value,
        .jsonb_each, .jsonb_each_text, .json_each, .json_each_text => .key_value,
        .jsonb_object_keys, .json_object_keys, .string_to_table => .named,
        .jsonb_to_record, .jsonb_to_recordset, .json_to_record, .json_to_recordset => .coldef,
        .pg_get_keywords => .keywords,
        else => .composite,
    };
}

/// The document argument is jsonb (else json; string_to_table: text).
pub fn binary(f: SetFn) bool {
    return switch (f) {
        .jsonb_array_elements, .jsonb_array_elements_text, .jsonb_each, .jsonb_each_text, .jsonb_object_keys,
        .jsonb_to_record, .jsonb_to_recordset, .jsonb_populate_record, .jsonb_populate_recordset, .jsonb_populate_record_valid => true,
        else => false,
    };
}

/// Values as text (the *_text forms).
pub fn asText(f: SetFn) bool {
    return f == .jsonb_array_elements_text or f == .json_array_elements_text or f == .jsonb_each_text or f == .json_each_text;
}

/// Returns a set (proretset): to_record and populate_record return one row.
pub fn returnsSet(f: SetFn) bool {
    return switch (f) {
        .jsonb_to_record, .json_to_record, .jsonb_populate_record, .json_populate_record, .jsonb_populate_record_valid => false,
        else => true,
    };
}

/// The type of a value / each column (value shapes) and of `key`.
pub fn valueType(f: SetFn) ast.Type {
    if (asText(f) or f == .string_to_table or f == .jsonb_object_keys or f == .json_object_keys) return .text;
    return if (binary(f)) .jsonb else .json;
}

/// pg_proc OIDs of PostgreSQL 18 (the functions before
/// jsonb_populate_record_valid).
pub const proc_oids = [_]u32{ 3219, 3465, 3255, 3256, 3208, 3932, 3258, 3259, 3931, 3957, 3490, 3491, 3204, 3205, 3209, 3475, 3960, 3961, 6160 };

/// A composite field's type: a composite array's field is record[]
/// (typmod 2287) with the element type's OID in its typmod.
pub fn fieldType(oid: u32, typmod: i32) @TypeOf(types.oidType(0, 0)) {
    if (oid == types.record_array_oid and typmod > 0) return .{ .ty = types.arrayType(.record).?, .typmod = typmod };
    return types.oidType(oid, typmod);
}

pub fn Rows(comptime config: types.Config, comptime E: type) type {
    const V = types.Values(config);
    const Io = value_module.Io(config);
    const J = Io.Documents;
    return struct {
        /// The output columns of a FROM call (excluding ORDINALITY).
        pub const Columns = struct { tys: []const ast.Type, typmods: []const i32, names: []const V.Name, keys: []const []const u8 = &.{}, domains: []const u32 = &.{} };
        /// Receives each row's cells (valid during the call); false stops.
        pub const Sink = struct { context: *anyopaque, row: *const fn (*anyopaque, []const V.Cell) Error!bool };

        fn node(ctx: *const E.Context, id: u16) *const ast.Node {
            return &ctx.pool.nodes[id];
        }

        fn describe(ctx: *const E.Context, err: Error, comptime format: []const u8, args: anytype) Error {
            if (ctx.session.report) |report| _ = report.begin(err).message(format, args);
            return err;
        }

        fn checkpoint(ctx: *const E.Context) Error!void {
            try ctx.session.checkpoint();
        }

        fn textCell(bytes: []const u8) Error!V.Cell {
            return E.textCell(bytes);
        }

        /// A text value: out of line in the statement value region when
        /// longer than a cell (value-heap lane).
        fn textValue(ctx: *const E.Context, bytes: []const u8) Error!V.Cell {
            return .{ .text = try Io.textIn(bytes, ctx.session) };
        }

        /// A jsonb sub-value; one longer than a cell is copied out of line.
        fn jsonbCell(ctx: *const E.Context, bytes: []const u8, at: usize) Error!V.Cell {
            var text: V.Text = .{};
            const size = jsonb.sizeAt(bytes, at);
            if (size > config.text_bytes) return .{ .jsonb = try Io.textIn(bytes[at..][0..size], ctx.session) };
            text.len = J.copyValue(bytes, at, &text.bytes).len;
            return .{ .jsonb = text };
        }

        /// A jsonb sub-value as text (_text forms): strings unquoted, JSON
        /// null as SQL NULL. Text longer than a cell renders out of line.
        fn jsonbText(ctx: *const E.Context, bytes: []const u8, at: usize) Error!V.Cell {
            var result: Io.Growing = undefined;
            result.init(ctx.session);
            var out: J.Text = .{ .bytes = result.out.bytes };
            const present = J.renderText(bytes, at, &out) catch |err| {
                result.out.full = err == error.TextCapacity;
                return result.failure(err);
            };
            if (!present) {
                result.discard();
                return .null_value;
            }
            result.out.len = out.len;
            return .{ .text = try result.finish(ctx.session) };
        }

        /// A raw JSON-text value: as json, or as text (_text forms).
        fn rawCell(text: []const u8, item: J.RawIterator.Item, as_text: bool, ctx: *const E.Context) Error!V.Cell {
            if (!as_text) return textValue(ctx, text[item.start..item.end]);
            var out: J.Buffer = .{};
            if (!try J.rawText(text, item.start, item.end, &out, ctx.session.control)) return .null_value;
            return textCell(out.bytes[0..out.len]);
        }

        /// One row for a key/value set call in a select list: an anonymous
        /// record (key text, value).
        fn pairRecord(ctx: *const E.Context, key: *const V.Cell, value: *const V.Cell, value_type: ast.Type) Error!V.Cell {
            var out: V.Text = .{};
            var builder = try Io.recordBuilder(&out, types.record_oid, ctx.session);
            try builder.append(.text, -1, key);
            try builder.append(types.dataTypeOf(value_type), -1, value);
            try Io.finishRecord(&builder, ctx.session);
            return .{ .record = out };
        }

        /// pg_get_keywords() in a select list: each word as a record.
        noinline fn keywordRecords(ctx: *const E.Context, sink: anytype) Error!void {
            const list = @import("keywords.sig");
            for (&list.words) |entry| {
                try checkpoint(ctx);
                const keyword: list.Keyword = .of(entry);
                const cells = [keyword_fields.len]V.Cell{
                    try textCell(keyword.word),           .{ .pg_internal_char = keyword.category },
                    .{ .boolean = keyword.bare_label },   try textCell(keyword.categoryText()),
                    try textCell(keyword.labelText()),
                };
                var out: V.Text = .{};
                var builder = try Io.recordBuilder(&out, types.record_oid, ctx.session);
                for (&keyword_fields, &cells) |*field, *cell| try builder.append(types.dataTypeOf(field.ty), -1, cell);
                try Io.finishRecord(&builder, ctx.session);
                const record: V.Cell = .{ .record = out };
                if (!try sink.row(sink.context, &record)) return;
            }
        }

        /// The rows of a call in FROM.
        pub fn produce(ctx: *const E.Context, call: *const ast.Node, columns: Columns, sink: Sink) Error!void {
            const f = of(call);
            switch (shape(f)) {
                .coldef, .composite => return recordRows(ctx, call, f, columns, sink),
                else => {},
            }
            const Adapter = struct {
                sink: Sink,
                fn row(raw: *anyopaque, cells: []const V.Cell) Error!bool {
                    const self: *@This() = @ptrCast(@alignCast(raw));
                    return self.sink.row(self.sink.context, cells);
                }
            };
            var adapter: Adapter = .{ .sink = sink };
            return iterate(ctx, call, f, &adapter, Adapter.row);
        }

        /// The values of a set-returning call in a select list (ProjectSet).
        pub fn selectRows(ctx: *const E.Context, call: *const ast.Node, sink: anytype) Error!void {
            const f = of(call);
            const Single = struct {
                sink: @TypeOf(sink),
                ctx: *const E.Context,
                pairs: bool,
                value_type: ast.Type,
                fn row(raw: *anyopaque, cells: []const V.Cell) Error!bool {
                    const self: *@This() = @ptrCast(@alignCast(raw));
                    if (!self.pairs) return self.sink.row(self.sink.context, &cells[0]);
                    const record = try pairRecord(self.ctx, &cells[0], &cells[1], self.value_type);
                    return self.sink.row(self.sink.context, &record);
                }
            };
            switch (shape(f)) {
                .coldef => return error.UnsupportedStatement,
                .composite => return compositeValues(ctx, call, f, sink),
                .keywords => return keywordRecords(ctx, sink),
                else => {},
            }
            var single: Single = .{ .sink = sink, .ctx = ctx, .pairs = shape(f) == .key_value, .value_type = valueType(f) };
            return iterate(ctx, call, f, &single, Single.row);
        }

        /// json[b]_populate_record as an expression: its one value (sets
        /// are expanded by exec's ProjectSet).
        pub fn compositeValue(ctx: *const E.Context, call: *const ast.Node) Error!V.Cell {
            const f = of(call);
            if (returnsSet(f) or shape(f) != .composite) return error.UnsupportedStatement;
            const Capture = struct {
                context: *anyopaque,
                row: *const fn (*anyopaque, *const V.Cell) Error!bool,
                fn keep(raw: *anyopaque, cell: *const V.Cell) Error!bool {
                    const slot: *V.Cell = @ptrCast(@alignCast(raw));
                    slot.* = cell.*;
                    return false;
                }
            };
            var result: V.Cell = .null_value;
            if (f == .jsonb_populate_record_valid) {
                // Soft errors (populate_record_field's escontext): data
                // exceptions and domain violations make it false.
                compositeValues(ctx, call, f, Capture{ .context = &result, .row = Capture.keep }) catch |err| {
                    if (messages.softInputState(err) == null) return err;
                    if (ctx.session.report) |report| if (report.describes(err)) report.reset();
                    return .{ .boolean = false };
                };
                return .{ .boolean = true };
            }
            try compositeValues(ctx, call, f, Capture{ .context = &result, .row = Capture.keep });
            return result;
        }

        /// json[b]_populate_record[set] in a select list: each row as a
        /// value of the base's composite type (populate_record's result).
        fn compositeValues(ctx: *const E.Context, call: *const ast.Node, f: SetFn, sink: anytype) Error!void {
            var oid: u32 = @intCast(@max(call.typmod, 0));
            var tys: [config.columns]ast.Type = undefined;
            var typmods: [config.columns]i32 = undefined;
            var field_names: [config.columns]V.Name = undefined;
            var data_types: [config.columns]types.DataType = undefined;
            var width: usize = 0;
            if (oid == 0) {
                // A ROW(...) base: its fields' types, named f1, f2, ...
                oid = types.record_oid;
                const base = try E.eval(ctx, call.b);
                // A NULL anonymous record: get_record_type_from_query's
                // error (the base names no row type).
                if (base == .null_value) {
                    if (ctx.session.report) |report| _ = report.begin(error.UnsupportedStatement).message("could not determine row type for result of {s}", .{nameOf(f)})
                        .hint("Provide a non-null record argument, or call the function in the FROM clause using a column definition list.", .{});
                    return error.UnsupportedStatement;
                }
                if (base == .record) {
                    var reader = V.Records.Reader.init(base.record.slice());
                    var field: V.Records.Field = .{};
                    while (reader.next(&field)) : (width += 1) {
                        if (width == tys.len) return error.ColumnCapacity;
                        tys[width] = types.typeOfData(field.data_type);
                        typmods[width] = field.typmod;
                        field_names[width] = .{};
                        data_types[width] = field.data_type;
                    }
                }
            } else {
                const layout = value_module.compositeLayout(ctx.session, oid) orelse return error.UndefinedObject;
                var fields: catalog_objects.CompositeFields = .{ .bytes = layout };
                while (fields.next()) |field| : (width += 1) {
                    if (width == tys.len) return error.ColumnCapacity;
                    const typed = fieldType(field.oid, field.typmod) orelse return error.UnsupportedStatement;
                    tys[width] = typed.ty;
                    typmods[width] = typed.typmod;
                    field_names[width] = .{};
                    data_types[width] = types.dataTypeOf(typed.ty);
                }
            }
            const Composite = struct {
                sink: @TypeOf(sink),
                ctx: *const E.Context,
                oid: u32,
                /// A domain over the composite type (the call's nominal).
                domain: u32,
                data_types: []const types.DataType,
                typmods: []const i32,
                fn row(raw: *anyopaque, cells: []const V.Cell) Error!bool {
                    const self: *@This() = @ptrCast(@alignCast(raw));
                    var out: V.Text = .{};
                    var builder = try Io.recordBuilder(&out, self.oid, self.ctx.session);
                    builder.stamp = Io.statementStamp(self.ctx.session, self.oid);
                    errdefer builder.discard();
                    for (cells, 0..) |*cell, index| try builder.append(self.data_types[index], self.typmods[index], cell);
                    try Io.finishRecord(&builder, self.ctx.session);
                    const record: V.Cell = .{ .record = out };
                    try value_module.checkDomain(self.ctx.session, self.domain, &record);
                    return self.sink.row(self.sink.context, &record);
                }
            };
            var composite: Composite = .{ .sink = sink, .ctx = ctx, .oid = oid, .domain = call.nominal, .data_types = data_types[0..width], .typmods = typmods[0..width] };
            return recordRows(ctx, call, f, .{ .tys = tys[0..width], .typmods = typmods[0..width], .names = field_names[0..width] }, .{ .context = &composite, .row = Composite.row });
        }

        /// The value / key-value / name rows of every non-record SetFn.
        fn iterate(ctx: *const E.Context, call: *const ast.Node, f: SetFn, context: *anyopaque, emit: *const fn (*anyopaque, []const V.Cell) Error!bool) Error!void {
            if (f == .string_to_table) return stringToTable(ctx, call, context, emit);
            const document = try E.eval(ctx, call.b);
            if (document == .null_value) return;
            const as_text = asText(f);
            var cells: [2]V.Cell = undefined;
            if (binary(f)) {
                const bytes = document.jsonb.slice();
                const tag: jsonb.Tag = @enumFromInt(bytes[0]);
                switch (shape(f)) {
                    .value => if (tag != .array) return describe(ctx, error.InvalidParameterValue, "cannot extract elements from {s}", .{if (tag == .object) "an object" else "a scalar"}),
                    .key_value => if (tag != .object) return describe(ctx, error.InvalidParameterValue, "cannot call {s} on a non-object", .{nameOf(f)}),
                    else => if (tag != .object) return describe(ctx, error.InvalidParameterValue, "cannot call {s} on {s}", .{ nameOf(f), if (tag == .array) "an array" else "a scalar" }),
                }
                var members = jsonb.Members.init(bytes, 0);
                while (members.next()) |member| {
                    try checkpoint(ctx);
                    switch (shape(f)) {
                        .value => {
                            cells[0] = if (as_text) try jsonbText(ctx, bytes, member.value) else try jsonbCell(ctx, bytes, member.value);
                            if (!try emit(context, cells[0..1])) return;
                        },
                        .key_value => {
                            cells[0] = try textCell(member.key);
                            cells[1] = if (as_text) try jsonbText(ctx, bytes, member.value) else try jsonbCell(ctx, bytes, member.value);
                            if (!try emit(context, cells[0..2])) return;
                        },
                        else => {
                            cells[0] = try textCell(member.key);
                            if (!try emit(context, cells[0..1])) return;
                        },
                    }
                }
                return;
            }
            const text = document.text.slice();
            var root: J.RawIterator.Root = .scalar;
            var items = try J.RawIterator.init(text, ctx.session.control, &root);
            switch (shape(f)) {
                .value => if (root != .array) return describe(ctx, error.InvalidParameterValue, "cannot call {s} on {s}", .{ nameOf(f), if (root == .object) "a non-array" else "a scalar" }),
                .key_value => if (root != .object) return describe(ctx, error.InvalidParameterValue, "cannot deconstruct {s}", .{if (root == .array) "an array as an object" else "a scalar"}),
                else => if (root != .object) return describe(ctx, error.InvalidParameterValue, "cannot call {s} on {s}", .{ nameOf(f), if (root == .array) "an array" else "a scalar" }),
            }
            while (try items.next()) |item| {
                try checkpoint(ctx);
                switch (shape(f)) {
                    .value => {
                        cells[0] = try rawCell(text, item, as_text, ctx);
                        if (!try emit(context, cells[0..1])) return;
                    },
                    .key_value => {
                        cells[0] = try textCell(item.key);
                        cells[1] = try rawCell(text, item, as_text, ctx);
                        if (!try emit(context, cells[0..2])) return;
                    },
                    else => {
                        cells[0] = try textCell(item.key);
                        if (!try emit(context, cells[0..1])) return;
                    },
                }
            }
        }

        /// string_to_table(text, delimiter [, null_string]) (text_to_table):
        /// a NULL delimiter splits into characters, an empty one returns
        /// the whole string; a NULL input gives no row.
        fn stringToTable(ctx: *const E.Context, call: *const ast.Node, context: *anyopaque, emit: *const fn (*anyopaque, []const V.Cell) Error!bool) Error!void {
            const input = try E.eval(ctx, call.b);
            const delimiter_id = node(ctx, call.b).next;
            const delimiter = try E.eval(ctx, delimiter_id);
            const null_id = node(ctx, delimiter_id).next;
            const null_string: V.Cell = if (null_id == none) .null_value else try E.eval(ctx, null_id);
            if (input == .null_value) return;
            const text = input.text.slice();
            var cells: [1]V.Cell = undefined;
            const Field = struct {
                fn cell(c: *const E.Context, field: []const u8, nulls: *const V.Cell) Error!V.Cell {
                    if (nulls.* != .null_value and types.same(field, nulls.text.slice())) return .null_value;
                    return textValue(c, field);
                }
            };
            if (delimiter == .null_value) {
                var at: usize = 0;
                while (at < text.len) {
                    try checkpoint(ctx);
                    const width = @min(strings.widthAt(text, at), text.len - at);
                    cells[0] = try Field.cell(ctx, text[at..][0..width], &null_string);
                    if (!try emit(context, &cells)) return;
                    at += width;
                }
                return;
            }
            const separator = delimiter.text.slice();
            if (text.len == 0) return;
            if (separator.len == 0) {
                cells[0] = try Field.cell(ctx, text, &null_string);
                _ = try emit(context, &cells);
                return;
            }
            var start: usize = 0;
            while (true) {
                try checkpoint(ctx);
                const found = std.mem.indexOfPos(u8, text, start, separator);
                const end = found orelse text.len;
                cells[0] = try Field.cell(ctx, text[start..end], &null_string);
                if (!try emit(context, &cells)) return;
                if (found == null) return;
                start = end + separator.len;
            }
        }

        /// json[b]_to_record[set] and json[b]_populate_record[set]: one row
        /// per object, each column the member of its name converted to the
        /// column type (populate: missing members keep the base value).
        fn recordRows(ctx: *const E.Context, call: *const ast.Node, f: SetFn, columns: Columns, sink: Sink) Error!void {
            const populate = shape(f) == .composite;
            var base: V.Cell = .null_value;
            var document_id = call.b;
            if (populate) {
                base = try E.eval(ctx, call.b);
                document_id = node(ctx, call.b).next;
            }
            const document = try E.eval(ctx, document_id);
            var row: [config.columns]V.Cell = undefined;
            if (columns.tys.len > row.len) return error.ColumnCapacity;
            const width = columns.tys.len;
            // JSON keys match the column definition list's names, or the
            // composite type's field names (whatever aliases rename).
            var keys: [config.columns][]const u8 = undefined;
            for (columns.names[0..width], 0..) |*name, index| keys[index] = name.slice();
            // Domain attributes: populate_record_field's domain_check on
            // every field, found in the JSON or not.
            var domains: [config.columns]u32 = @splat(0);
            var anonymous: [config.columns][8]u8 = undefined;
            if (populate) {
                const oid: u32 = @intCast(@max(node(ctx, call.b).typmod, 0));
                if (oid == 0 and base == .record) {
                    // A ROW(...) base: keys f1, f2, ...
                    for (keys[0..width], 0..) |*key, index| {
                        if (key.len != 0) continue;
                        key.* = std.fmt.bufPrint(&anonymous[index], "f{d}", .{index + 1}) catch return error.ColumnCapacity;
                    }
                }
                if (value_module.compositeLayout(ctx.session, oid)) |layout| {
                    var fields: catalog_objects.CompositeFields = .{ .bytes = layout };
                    var index: usize = 0;
                    while (fields.next()) |field| : (index += 1) {
                        if (index == width) break;
                        keys[index] = field.name;
                        domains[index] = field.domain;
                    }
                }
            }
            const matched: Columns = .{ .tys = columns.tys, .typmods = columns.typmods, .names = columns.names, .keys = keys[0..width], .domains = domains[0..width] };
            const set = returnsSet(f);
            if (document == .null_value) {
                // to_record(NULL) is one row (of the base's values); a set
                // of NULL is none.
                if (set) return;
                try baseValues(ctx, &base, row[0..width], matched);
                _ = try sink.row(sink.context, row[0..width]);
                return;
            }
            const set_name = nameOf(f);
            if (binary(f)) {
                const bytes = document.jsonb.slice();
                const tag: jsonb.Tag = @enumFromInt(bytes[0]);
                if (!set) {
                    if (tag != .object) return describe(ctx, error.InvalidParameterValue, "cannot call populate_composite on {s}", .{if (tag == .array) "an array" else "a scalar"});
                    try baseValues(ctx, &base, row[0..width], matched);
                    try fillBinary(ctx, bytes, 0, row[0..width], matched);
                    try checkDomains(ctx, row[0..width], matched);
                    _ = try sink.row(sink.context, row[0..width]);
                    return;
                }
                if (tag != .array) return describe(ctx, error.InvalidParameterValue, "cannot call {s} on a non-array", .{set_name});
                var members = jsonb.Members.init(bytes, 0);
                while (members.next()) |member| {
                    try checkpoint(ctx);
                    if (bytes[member.value] != @intFromEnum(jsonb.Tag.object)) return describe(ctx, error.InvalidParameterValue, "argument of {s} must be an array of objects", .{set_name});
                    try baseValues(ctx, &base, row[0..width], matched);
                    try fillBinary(ctx, bytes, member.value, row[0..width], matched);
                    try checkDomains(ctx, row[0..width], matched);
                    if (!try sink.row(sink.context, row[0..width])) return;
                }
                return;
            }
            const text = document.text.slice();
            var root: J.RawIterator.Root = .scalar;
            var items = try J.RawIterator.init(text, ctx.session.control, &root);
            if (!set) {
                if (root != .object) return describe(ctx, error.InvalidParameterValue, "cannot call populate_composite on {s}", .{if (root == .array) "an array" else "a scalar"});
                try baseValues(ctx, &base, row[0..width], matched);
                try fillText(ctx, text, items, row[0..width], matched);
                try checkDomains(ctx, row[0..width], matched);
                _ = try sink.row(sink.context, row[0..width]);
                return;
            }
            if (root != .array) return describe(ctx, error.InvalidParameterValue, "cannot call {s} on {s}", .{ set_name, if (root == .object) "an object" else "a scalar" });
            while (try items.next()) |item| {
                try checkpoint(ctx);
                if (text[item.start] != '{') return describe(ctx, error.InvalidParameterValue, "argument of {s} must be an array of objects", .{set_name});
                var root_inner: J.RawIterator.Root = .scalar;
                const inner = try J.RawIterator.init(text[item.start..item.end], ctx.session.control, &root_inner);
                try baseValues(ctx, &base, row[0..width], matched);
                try fillText(ctx, text[item.start..item.end], inner, row[0..width], matched);
                try checkDomains(ctx, row[0..width], matched);
                if (!try sink.row(sink.context, row[0..width])) return;
            }
        }

        /// CoerceToDomain on each domain attribute's value, in attribute
        /// order (23502 / 23514 with the domain's messages).
        fn checkDomains(ctx: *const E.Context, row: []const V.Cell, columns: Columns) Error!void {
            for (columns.domains, 0..) |domain, index| {
                if (domain == 0 or index >= row.len) continue;
                try value_module.checkDomain(ctx.session, domain, &row[index]);
            }
        }

        /// The base record's field values (populate), else NULLs.
        fn baseValues(ctx: *const E.Context, base: *const V.Cell, row: []V.Cell, columns: Columns) Error!void {
            _ = columns;
            for (row) |*cell| cell.* = .null_value;
            if (base.* != .record) return;
            const current = try Io.currentValue(base.*, ctx.session);
            var fields = V.Records.Reader.init(current.record.slice());
            var field: V.Records.Field = .{};
            var index: usize = 0;
            while (fields.next(&field)) : (index += 1) {
                if (index == row.len) break;
                row[index] = field.cell;
            }
        }

        fn columnIndex(columns: Columns, key: []const u8) ?usize {
            for (columns.keys, 0..) |name, index| if (types.same(name, key)) return index;
            return null;
        }

        fn fillBinary(ctx: *const E.Context, bytes: []const u8, object: usize, row: []V.Cell, columns: Columns) Error!void {
            var members = jsonb.Members.init(bytes, object);
            while (members.next()) |member| {
                const index = columnIndex(columns, member.key) orelse continue;
                // populate_record_field: a composite field starts from the
                // base record's value of it (populate_composite's defaultval).
                const prior = row[index];
                row[index] = try convertBinary(ctx, bytes, member.value, columns.tys[index], columns.typmods[index], member.key, &prior);
            }
        }

        fn fillText(ctx: *const E.Context, text: []const u8, items_in: J.RawIterator, row: []V.Cell, columns: Columns) Error!void {
            var items = items_in;
            while (try items.next()) |item| {
                const index = columnIndex(columns, item.key) orelse continue;
                const prior = row[index];
                row[index] = try convertRaw(ctx, text, item.start, item.end, columns.tys[index], columns.typmods[index], item.key, &prior);
            }
        }

        /// A column value from text through the type's input function.
        fn fromText(ctx: *const E.Context, bytes: []const u8, ty: ast.Type, typmod: i32) Error!V.Cell {
            const cell = try textValue(ctx, bytes);
            if (ty == .text and typmod < 0) return cell;
            // A composite (or composite array) type is named by the typmod.
            if (ty == .record or types.recordArray(ty)) return E.cast(cell, .text, ty, typmod, ctx.session);
            return Io.applyTypmod(try E.cast(cell, .text, ty, -1, ctx.session), ty, typmod) catch |err| {
                // The input function's typmod coercion (character(n) ...).
                if (ctx.session.report) |report| messages.describeTypmod(report, err, types.elementType(ty) orelse ty, typmod, 0);
                return err;
            };
        }

        fn expectedArray(ctx: *const E.Context, key: []const u8) Error {
            if (ctx.session.report) |report| {
                const builder = report.begin(error.InvalidTextRepresentation).message("expected JSON array", .{});
                // json_populate_type names no key.
                if (key.len != 0) _ = builder.hint("See the value of key \"{s}\".", .{key});
            }
            return error.InvalidTextRepresentation;
        }

        /// json_populate_type of a JSONB value (JSON_QUERY / JSON_TABLE
        /// RETURNING an array or composite type): an array needs a JSON
        /// array, a composite a JSON object; other types read the value's
        /// text as populate_record_field does.
        pub fn populateType(ctx: *const E.Context, bytes: []const u8, at: usize, ty: ast.Type, typmod: i32) Error!V.Cell {
            const tag: jsonb.Tag = @enumFromInt(bytes[at]);
            if (tag == .null_value) return .null_value;
            if (types.isArray(ty) and tag != .array) return expectedArray(ctx, "");
            if (ty == .record and typmod > 0 and tag == .string) return describe(ctx, error.InvalidParameterValue, "cannot call populate_composite on {s}", .{"a scalar"});
            return convertBinary(ctx, bytes, at, ty, typmod, "", null);
        }

        /// populate_record_field over a JSONB value.
        fn convertBinary(ctx: *const E.Context, bytes: []const u8, at: usize, ty: ast.Type, typmod: i32, key: []const u8, base: ?*const V.Cell) Error!V.Cell {
            const tag: jsonb.Tag = @enumFromInt(bytes[at]);
            if (tag == .null_value) return .null_value;
            if (ty == .jsonb) return jsonbCell(ctx, bytes, at);
            var text: V.Text = .{};
            var out: J.Text = .{ .bytes = &text.bytes };
            if (ty == .record and typmod > 0) return compositeField(ctx, bytes, at, @intCast(typmod), base);
            if (types.isArray(ty) and tag != .string) {
                if (tag != .array) return expectedArray(ctx, key);
                var dims: ArrayDims = .{};
                try arrayShape(ctx, &dims, bytes, at, 1, key);
                // makeMdArrayResult: a dimension of length 0 is an empty array.
                if (dims.empty()) return fromText(ctx, "{}", ty, typmod);
                var literal: ArrayLiteral = .{};
                try binaryArrayLiteral(ctx, bytes, at, &literal, types.elementType(ty).?, typmod, dims.ndims, 1);
                return fromText(ctx, literal.slice(), ty, typmod);
            }
            // A json column keeps the value's JSON text (a string quoted).
            if (tag == .string and ty != .json) {
                try out.append(jsonb.stringAt(bytes, at));
            } else try J.render(bytes, at, &out);
            text.len = out.len;
            if (ty == .json) return .{ .text = text };
            return fromText(ctx, text.slice(), ty, typmod);
        }

        /// populate_record_field over a raw JSON-text value.
        fn convertRaw(ctx: *const E.Context, text: []const u8, start: usize, end: usize, ty: ast.Type, typmod: i32, key: []const u8, base: ?*const V.Cell) Error!V.Cell {
            const first = text[start];
            if (first == 'n') return .null_value;
            if (ty == .json) return textValue(ctx, text[start..end]);
            if (ty == .jsonb) {
                var buffer: J.Buffer = .{};
                try J.rawToJsonb(text, start, end, &buffer, ctx.session.control);
                if (buffer.len > config.text_bytes) return error.TextCapacity;
                var value: V.Text = .{ .len = buffer.len };
                @memcpy(value.bytes[0..buffer.len], buffer.bytes[0..buffer.len]);
                return .{ .jsonb = value };
            }
            if (ty == .record and typmod > 0) {
                // populate_composite: an object's fields, a string through
                // record_in.
                if (first == '"') {
                    var out: J.Buffer = .{};
                    _ = try J.rawText(text, start, end, &out, ctx.session.control);
                    return fromText(ctx, out.bytes[0..out.len], ty, typmod);
                }
                var buffer: J.Buffer = .{};
                try J.rawToJsonb(text, start, end, &buffer, ctx.session.control);
                return compositeField(ctx, buffer.bytes[0..buffer.len], 0, @intCast(typmod), base);
            }
            if (types.isArray(ty) and first != '"') {
                if (first != '[') return expectedArray(ctx, key);
                var buffer: J.Buffer = .{};
                try J.rawToJsonb(text, start, end, &buffer, ctx.session.control);
                var dims: ArrayDims = .{};
                try arrayShape(ctx, &dims, buffer.bytes[0..buffer.len], 0, 1, key);
                if (dims.empty()) return fromText(ctx, "{}", ty, typmod);
                var literal: ArrayLiteral = .{};
                const element = types.elementType(ty).?;
                if (element == .json) {
                    try rawArrayLiteral(text[start..end], ctx, &literal, dims.ndims, 1);
                } else try binaryArrayLiteral(ctx, buffer.bytes[0..buffer.len], 0, &literal, element, typmod, dims.ndims, 1);
                return fromText(ctx, literal.slice(), ty, typmod);
            }
            var out: J.Buffer = .{};
            _ = try J.rawText(text, start, end, &out, ctx.session.control);
            return fromText(ctx, out.bytes[0..out.len], ty, typmod);
        }

        /// PopulateArrayContext: dimensions found so far.
        const ArrayDims = struct {
            ndims: usize = 0,
            dims: [7]i64 = @splat(-1),
            sizes: [7]i64 = @splat(0),

            fn empty(self: *const ArrayDims) bool {
                if (self.sizes[0] == 0) return true;
                for (self.dims[1..self.ndims]) |dim| if (dim == 0) return true;
                return false;
            }
        };

        /// populate_array_report_expected_array.
        fn expectedArrayAt(ctx: *const E.Context, found: *const ArrayDims, ndim: usize, key: []const u8) Error {
            if (ndim == 0) return expectedArray(ctx, key);
            if (ctx.session.report) |report| {
                var indices: [96]u8 = undefined;
                var len: usize = 0;
                for (found.sizes[0..ndim]) |size| {
                    const written = std.fmt.bufPrint(indices[len..], "[{d}]", .{size}) catch break;
                    len += written.len;
                }
                const builder = report.begin(error.InvalidTextRepresentation).message("expected JSON array", .{});
                if (key.len != 0) _ = builder.hint("See the array element {s} of key \"{s}\".", .{ indices[0..len], key }) else _ = builder.hint("See the array element {s}.", .{indices[0..len]});
            }
            return error.InvalidTextRepresentation;
        }

        /// populate_array_dim_jsonb's shape checks (the elements are
        /// converted from the array literal afterwards).
        fn arrayShape(ctx: *const E.Context, found: *ArrayDims, bytes: []const u8, at: usize, ndim: usize, key: []const u8) Error!void {
            if (ndim > 6) return error.ProgramLimitExceeded;
            if (bytes[at] != @intFromEnum(jsonb.Tag.array)) return expectedArrayAt(ctx, found, ndim - 1, key);
            var members = jsonb.Members.init(bytes, at);
            var peek = members;
            const first = peek.next();
            if (found.ndims == 0 and (first == null or bytes[first.?.value] != @intFromEnum(jsonb.Tag.array))) found.ndims = ndim;
            while (members.next()) |member| {
                if (found.ndims > 0 and ndim >= found.ndims) {
                    found.sizes[ndim - 1] += 1;
                    continue;
                }
                try arrayShape(ctx, found, bytes, member.value, ndim + 1, key);
                // populate_array_check_dimension.
                const size = found.sizes[ndim];
                if (found.dims[ndim] == -1) {
                    found.dims[ndim] = size;
                } else if (found.dims[ndim] != size) {
                    if (ctx.session.report) |report| _ = report.begin(error.InvalidTextRepresentation).message("malformed JSON array", .{}).detail("Multidimensional arrays must have sub-arrays with matching dimensions.", .{});
                    return error.InvalidTextRepresentation;
                }
                found.sizes[ndim] = 0;
                found.sizes[ndim - 1] += 1;
            }
        }

        const ArrayLiteral = struct {
            bytes: [config.text_bytes * 2 + 64]u8 = undefined,
            len: usize = 0,
            fn add(self: *ArrayLiteral, data: []const u8) Error!void {
                if (data.len > self.bytes.len - self.len) return error.TextCapacity;
                @memcpy(self.bytes[self.len..][0..data.len], data);
                self.len += data.len;
            }
            fn slice(self: *const ArrayLiteral) []const u8 {
                return self.bytes[0..self.len];
            }
        };

        /// populate_composite of a field: a JSONB object's fields as a
        /// value of composite type `oid`, a string through record_in.
        fn compositeField(ctx: *const E.Context, bytes: []const u8, at: usize, oid: u32, base: ?*const V.Cell) Error!V.Cell {
            const tag: jsonb.Tag = @enumFromInt(bytes[at]);
            switch (tag) {
                .object => {},
                .string => return fromText(ctx, jsonb.stringAt(bytes, at), .record, @intCast(oid)),
                else => return describe(ctx, error.InvalidParameterValue, "cannot call populate_composite on {s}", .{if (tag == .array) "an array" else "a scalar"}),
            }
            try checkpoint(ctx);
            const layout = value_module.compositeLayout(ctx.session, oid) orelse return error.UndefinedObject;
            var tys: [config.columns]ast.Type = undefined;
            var typmods: [config.columns]i32 = undefined;
            var keys: [config.columns][]const u8 = undefined;
            var domains: [config.columns]u32 = undefined;
            var width: usize = 0;
            var fields: catalog_objects.CompositeFields = .{ .bytes = layout };
            while (fields.next()) |field| : (width += 1) {
                if (width == tys.len) return error.ColumnCapacity;
                const typed = fieldType(field.oid, field.typmod) orelse return error.UnsupportedStatement;
                tys[width] = typed.ty;
                typmods[width] = typed.typmod;
                keys[width] = field.name;
                domains[width] = field.domain;
            }
            const columns: Columns = .{ .tys = tys[0..width], .typmods = typmods[0..width], .names = &.{}, .keys = keys[0..width], .domains = domains[0..width] };
            var row: [config.columns]V.Cell = undefined;
            if (base) |prior| try baseValues(ctx, prior, row[0..width], columns) else for (row[0..width]) |*cell| cell.* = .null_value;
            try fillBinary(ctx, bytes, at, row[0..width], columns);
            try checkDomains(ctx, row[0..width], columns);
            var out: V.Text = .{};
            var builder = try Io.recordBuilder(&out, oid, ctx.session);
            builder.stamp = Io.statementStamp(ctx.session, oid);
            errdefer builder.discard();
            for (row[0..width], 0..) |*cell, index| try builder.append(types.dataTypeOf(tys[index]), typmods[index], cell);
            try Io.finishRecord(&builder, ctx.session);
            return .{ .record = out };
        }

        fn quoted(out: *ArrayLiteral, data: []const u8) Error!void {
            try out.add("\"");
            for (data) |c| {
                if (c == '"' or c == '\\') try out.add("\\");
                try out.add(&.{c});
            }
            try out.add("\"");
        }

        /// A JSON array as an array input literal ({...}, nested arrays as
        /// nested braces down to `ndims`, deeper values elements, strings
        /// quoted, null as NULL). Elements of json / jsonb arrays keep
        /// their JSON text; composite elements populate_composite.
        fn binaryArrayLiteral(ctx: *const E.Context, bytes: []const u8, at: usize, out: *ArrayLiteral, element: ast.Type, typmod: i32, ndims: usize, depth: usize) Error!void {
            try out.add("{");
            var members = jsonb.Members.init(bytes, at);
            var first = true;
            while (members.next()) |member| {
                if (!first) try out.add(",");
                first = false;
                const tag: jsonb.Tag = @enumFromInt(bytes[member.value]);
                if (tag == .null_value) {
                    try out.add("NULL");
                } else if (tag == .array and depth < ndims) {
                    try binaryArrayLiteral(ctx, bytes, member.value, out, element, typmod, ndims, depth + 1);
                } else if (element == .record and typmod > 0 and tag != .string) {
                    const record = try compositeField(ctx, bytes, member.value, @intCast(typmod), null);
                    const shown = try E.cast(record, .record, .text, -1, ctx.session);
                    try quoted(out, shown.text.slice());
                } else {
                    var text: V.Text = .{};
                    var rendered: J.Text = .{ .bytes = &text.bytes };
                    if (tag == .string and element != .json and element != .jsonb) try rendered.append(jsonb.stringAt(bytes, member.value)) else try J.render(bytes, member.value, &rendered);
                    try quoted(out, text.bytes[0..rendered.len]);
                }
            }
            try out.add("}");
        }

        /// binaryArrayLiteral over raw JSON text for a json[] column: each
        /// element keeps its text as written.
        fn rawArrayLiteral(text: []const u8, ctx: *const E.Context, out: *ArrayLiteral, ndims: usize, depth: usize) Error!void {
            try out.add("{");
            var root: J.RawIterator.Root = .scalar;
            var items = try J.RawIterator.init(text, ctx.session.control, &root);
            var first = true;
            while (try items.next()) |item| {
                if (!first) try out.add(",");
                first = false;
                const c = text[item.start];
                if (c == 'n') {
                    try out.add("NULL");
                } else if (c == '[' and depth < ndims) {
                    try rawArrayLiteral(text[item.start..item.end], ctx, out, ndims, depth + 1);
                } else try quoted(out, text[item.start..item.end]);
            }
            try out.add("}");
        }
    };
}
