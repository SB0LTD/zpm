//! Evaluation of the B11 wave-4 types-ext functions and operators (Layer
//! 0): network address functions and arithmetic (network.sig), macaddr8.
//!
//! Operators of these types are bound as calls of `ext_op` whose
//! `integer` is the ast.Op and whose arguments are the operands (one for
//! a prefix operator); they are named ?column? like PostgreSQL's.
//! `TypesExt(config, E)` is instantiated by expr.sig's `Eval` (`E`).
const std = @import("std");
const types = @import("types.sig");
const ast = @import("ast.sig");
const value = @import("value.sig");
const network = @import("network.sig");
const geometry = @import("geometry.sig");
const geo_ops = @import("geo_ops.sig");
const multirange = @import("multirange.sig");
const xml_publish = @import("xml_publish.sig");
const xml_decl = @import("xml.sig");
const temporal = @import("temporal.sig");
const lexer = @import("lexer.sig");
const Error = types.Error;
const none = ast.none;

pub fn TypesExt(comptime config: types.Config, comptime E: type) type {
    const V = types.Values(config);
    return struct {
        fn node(ctx: *const E.Context, id: u16) *const ast.Node {
            return &ctx.pool.nodes[id];
        }

        fn textCell(bytes: []const u8) Error!V.Cell {
            if (bytes.len > config.text_bytes) return error.TextCapacity;
            var text: V.Text = .{ .len = bytes.len };
            @memcpy(text.bytes[0..bytes.len], bytes);
            return .{ .text = text };
        }

        /// Arguments of a call (at most four), NULL when absent.
        const Args = struct { cells: [4]V.Cell = @splat(.null_value), count: usize = 0 };

        fn arguments(ctx: *const E.Context, n: *const ast.Node) Error!Args {
            var out: Args = .{};
            var item = n.b;
            while (item != none and out.count < out.cells.len) : (item = node(ctx, item).next) {
                out.cells[out.count] = try E.eval(ctx, item);
                out.count += 1;
            }
            return out;
        }

        pub fn call(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            if (n.func == .multirange_constructor) return construct(ctx, n);
            const args = try arguments(ctx, n);
            // Every function here is strict.
            for (args.cells[0..args.count]) |*cell| if (cell.* == .null_value) return .null_value;
            const a = &args.cells[0];
            const b = &args.cells[1];
            if (n.func == .ext_op or n.func == .geo_call) if (geo_ops.decode(n.integer)) |which| return geoOps(ctx, which, &args);
            return switch (n.func) {
                .ext_op => if (a.* == .multirange or b.* == .multirange) multirangeOperator(@enumFromInt(n.integer), a, b) else operator(@enumFromInt(n.integer), a, b, args.count, n.ty) catch |err| return networkFailure(ctx, err, @enumFromInt(n.integer), a),
                .geo_call => geometryCall(ctx, @enumFromInt(n.integer), &args),
                .multirange_of => value.Io(config).multirangeOf(a, n.ty, ctx.session),
                .range_merge => blk: {
                    if (args.count == 2) {
                        // The smallest range covering both (range_merge(r, r)).
                        const x = R.decode(a.range.slice());
                        const y = R.decode(b.range.slice());
                        if (x.empty) break :blk b.*;
                        if (y.empty) break :blk a.*;
                        const lower = if (R.compareBounds(&x.lower, &y.lower) < 0) x.lower else y.lower;
                        const upper = if (R.compareBounds(&x.upper, &y.upper) > 0) x.upper else y.upper;
                        break :blk rangeCell(&(try R.make(x.subtype, lower, upper, false)));
                    }
                    break :blk rangeCell(&M.span(a.multirange.slice()));
                },
                .mr_call => blk: {
                    const span = M.span(a.multirange.slice());
                    break :blk switch (@as(ast.MultirangeFn, @enumFromInt(n.integer))) {
                        .lower => if (span.empty or span.lower.infinite) .null_value else span.lower.value,
                        .upper => if (span.empty or span.upper.infinite) .null_value else span.upper.value,
                        .isempty => .{ .boolean = span.empty },
                        .lower_inc => .{ .boolean = !span.empty and !span.lower.infinite and span.lower.inclusive },
                        .upper_inc => .{ .boolean = !span.empty and !span.upper.infinite and span.upper.inclusive },
                        .lower_inf => .{ .boolean = !span.empty and span.lower.infinite },
                        .upper_inf => .{ .boolean = !span.empty and span.upper.infinite },
                    };
                },
                .inet_abbrev => blk: {
                    var buffer: [64]u8 = undefined;
                    break :blk textCell(if (a.inet.cidr) network.abbrevCidr(&a.inet, &buffer) else network.format(&a.inet, false, &buffer));
                },
                .set_masklen => .{ .inet = network.setMasklen(&a.inet, b.integer) catch |err| {
                    if (ctx.session.report) |report| _ = report.begin(err).message("invalid mask length: {d}", .{b.integer});
                    return err;
                } },
                .hostmask => .{ .inet = network.hostmask(&a.inet) },
                .inet_merge => .{ .inet = network.merge(&a.inet, &b.inet) catch |err| return described(ctx, err, error.InvalidParameterValue, "cannot merge addresses from different families") },
                .inet_same_family => .{ .boolean = a.inet.family == b.inet.family },
                .macaddr8_set7bit => blk: {
                    var out = a.macaddr8;
                    out[0] |= 0x02;
                    break :blk .{ .macaddr8 = out };
                },
                .to_macaddr8 => .{ .macaddr8 = network.mac8FromMac(&a.macaddr) },
                .to_macaddr => .{ .macaddr = try network.macFromMac8(&a.macaddr8) },
                .mac_trunc => switch (a.*) {
                    .macaddr => |mac| .{ .macaddr = .{ mac[0], mac[1], mac[2], 0, 0, 0 } },
                    else => .{ .macaddr8 = .{ a.macaddr8[0], a.macaddr8[1], a.macaddr8[2], 0, 0, 0, 0, 0 } },
                },
                else => error.UnsupportedStatement,
            };
        }

        const R = V.Ranges;
        const M = V.Multiranges;
        const Io = value.Io(config);
        const P = xml_publish;

        /// An identifier of the statement (folded unless quoted).
        fn identText(ctx: *const E.Context, ident: ast.Ident, buffer: []u8) Error![]const u8 {
            if (ident.len > buffer.len) return error.NameCapacity;
            const len = ident.len;
            if (ident.quoted) {
                lexer.decodeQuotedIdentifier(ctx.source, .{ .start = ident.span.start, .end = ident.span.start + ident.span.len, .len = ident.len }, buffer);
            } else for (ident.span.slice(ctx.source)[0..len], 0..) |byte, index| {
                buffer[index] = types.lower(byte);
            }
            return buffer[0..len];
        }

        const base64_alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

        /// map_sql_value_to_xml_value: xml as is, booleans true/false,
        /// timestamps in XML Schema form, bytea in base64, arrays as
        /// <element> sequences, everything else its output text (escaped
        /// when `escape`).
        /// map_sql_value_to_xml_value's 22008 for an infinite date or
        /// timestamp.
        noinline fn xmlInfinite(session: *const value.Session, what: []const u8) Error {
            if (session.report) |report| _ = report.begin(error.DatetimeFieldOverflow).message("{s} out of range", .{what}).detail("XML does not support infinite {s} values.", .{what});
            return error.DatetimeFieldOverflow;
        }

        fn xmlValue(cell: *const V.Cell, escape: bool, session: *const value.Session, out: *P.Out) Error!void {
            switch (cell.*) {
                .null_value => {},
                .xml => |*text| try out.add(text.slice()),
                .boolean => |flag| try out.add(if (flag) "true" else "false"),
                .bytea => |*bytes| {
                    const data = bytes.slice();
                    // xmlbinary (B11 wave 5 xml lane): hex, or base64 with
                    // libxml2's CRLF after every 72 characters.
                    if (session.xml_binary_hex) {
                        const digits = "0123456789ABCDEF";
                        for (data) |byte| {
                            try out.byte(digits[byte >> 4]);
                            try out.byte(digits[byte & 15]);
                        }
                        return;
                    }
                    var index: usize = 0;
                    var line: usize = 0;
                    while (index < data.len) : (index += 3) {
                        if (line >= 72) {
                            try out.add(&.{ 13, 10 });
                            line = 0;
                        }
                        line += 4;
                        const rest = data.len - index;
                        const word: u32 = (@as(u32, data[index]) << 16) | (if (rest > 1) @as(u32, data[index + 1]) << 8 else 0) | (if (rest > 2) @as(u32, data[index + 2]) else 0);
                        try out.byte(base64_alphabet[word >> 18]);
                        try out.byte(base64_alphabet[(word >> 12) & 63]);
                        try out.byte(if (rest > 1) base64_alphabet[(word >> 6) & 63] else '=');
                        try out.byte(if (rest > 2) base64_alphabet[word & 63] else '=');
                    }
                },
                .array => |*items| {
                    var reader = V.Arrays.Reader.init(items.slice());
                    var element: V.Cell = undefined;
                    while (reader.next(&element)) {
                        if (element == .null_value) continue;
                        try out.add("<element>");
                        try xmlValue(&element, true, session, out);
                        try out.add("</element>");
                    }
                },
                // Text (of any length: out of line too) as is.
                .text => |*value_text| if (escape) try P.text(value_text.slice(), out) else try out.add(value_text.slice()),
                else => {
                    var buffer: [Io.format_bytes]u8 = undefined;
                    // Dates and timestamps in XML Schema form whatever the
                    // DateStyle; infinite ones are 22008.
                    const shown = switch (cell.*) {
                        .date => |days| blk: {
                            if (days == std.math.minInt(i32) or days == std.math.maxInt(i32)) return xmlInfinite(session, "date");
                            break :blk temporal.formatXsdDate(days, &buffer);
                        },
                        .timestamp => |us| blk: {
                            if (us == std.math.minInt(i64) or us == std.math.maxInt(i64)) return xmlInfinite(session, "timestamp");
                            break :blk temporal.formatXsdTimestamp(us, null, &buffer);
                        },
                        .timestamptz => |us| blk: {
                            if (us == std.math.minInt(i64) or us == std.math.maxInt(i64)) return xmlInfinite(session, "timestamp");
                            break :blk temporal.formatXsdTimestamp(us, &session.zone, &buffer);
                        },
                        else => try Io.format(cell, false, session, &buffer),
                    };
                    if (escape) try P.text(shown, out) else try out.add(shown);
                },
            }
        }

        /// XMLELEMENT, XMLFOREST, XMLCONCAT, XMLCOMMENT, XMLPI, XMLROOT. A
        /// result longer than a cell is out of line (Io.Growing).
        pub fn xmlCall(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            var result: Io.Growing = undefined;
            result.init(ctx.session);
            var evaluating = false;
            const built = xmlInto(ctx, n, &result, &evaluating) catch |err| {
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
            return .{ .xml = try result.finish(ctx.session) };
        }

        /// An argument, evaluated with the output so far held (it may spill
        /// into the statement value region itself).
        fn heldEval(ctx: *const E.Context, id: u16, result: *Io.Growing, evaluating: *bool) Error!V.Cell {
            result.hold();
            evaluating.* = true;
            const cell = try E.eval(ctx, id);
            evaluating.* = false;
            try result.rejoin();
            return cell;
        }

        /// The SQL/XML function's text into `result`; false: NULL.
        fn xmlInto(ctx: *const E.Context, n: *const ast.Node, result: *Io.Growing, evaluating: *bool) Error!bool {
            const out = &result.out;
            var name_buffer: [256]u8 = undefined;
            switch (n.func) {
                .xmlelement => {
                    const element = try identText(ctx, node(ctx, n.b).name, &name_buffer);
                    try out.byte('<');
                    const name_start = out.len;
                    try P.name(element, out);
                    const name_end = out.len;
                    var item = node(ctx, n.b).next;
                    for (0..@as(usize, @intCast(n.integer))) |_| {
                        const attribute = node(ctx, item);
                        const cell = try heldEval(ctx, attribute.b, result, evaluating);
                        if (cell != .null_value) {
                            try out.byte(' ');
                            try P.name(try identText(ctx, attribute.name, &name_buffer), out);
                            try out.add("=\"");
                            var value_text: V.Text = .{};
                            var value_out: P.Out = .{ .bytes = &value_text.bytes };
                            try xmlValue(&cell, false, ctx.session, &value_out);
                            try P.attribute(value_out.slice(), out);
                            try out.byte('"');
                        }
                        item = attribute.next;
                    }
                    var content = false;
                    while (item != none) : (item = node(ctx, item).next) {
                        const cell = try heldEval(ctx, item, result, evaluating);
                        if (cell == .null_value) continue;
                        if (!content) try out.byte('>');
                        content = true;
                        try xmlValue(&cell, true, ctx.session, out);
                    }
                    if (!content) {
                        try out.add("/>");
                        return true;
                    }
                    try out.add("</");
                    var tag: [512]u8 = undefined;
                    const tag_len = name_end - name_start;
                    if (tag_len > tag.len) return error.TextCapacity;
                    @memcpy(tag[0..tag_len], out.bytes[name_start..name_end]);
                    try out.add(tag[0..tag_len]);
                    try out.byte('>');
                    return true;
                },
                .xmlforest => {
                    var any = false;
                    var item = n.b;
                    while (item != none) : (item = node(ctx, item).next) {
                        const attribute = node(ctx, item);
                        const cell = try heldEval(ctx, attribute.b, result, evaluating);
                        if (cell == .null_value) continue;
                        any = true;
                        const tag = try identText(ctx, attribute.name, &name_buffer);
                        try out.byte('<');
                        try P.name(tag, out);
                        try out.byte('>');
                        try xmlValue(&cell, true, ctx.session, out);
                        try out.add("</");
                        try P.name(tag, out);
                        try out.byte('>');
                    }
                    return any;
                },
                .xmlconcat => {
                    // xmlconcat: each value's declaration is dropped; one is
                    // printed for their common version and standalone
                    // (print_xml_decl) in front of the values.
                    var any = false;
                    const start = out.len;
                    var global_standalone: i8 = 1;
                    var version_buffer: [64]u8 = undefined;
                    var version_len: ?usize = null;
                    var version_no_value = false;
                    // xmlconcat2 with one NULL: the other value as it is.
                    var kept_declaration: usize = 0;
                    var item = n.b;
                    while (item != none) : (item = node(ctx, item).next) {
                        const cell = try heldEval(ctx, item, result, evaluating);
                        if (cell == .null_value) continue;
                        if (kept_declaration != 0) {
                            std.mem.copyForwards(u8, out.bytes[start .. out.len - kept_declaration], out.bytes[start + kept_declaration .. out.len]);
                            out.len -= kept_declaration;
                            kept_declaration = 0;
                        }
                        const alone = n.integer == 1 and !any;
                        any = true;
                        const text = cell.xml.slice();
                        const declared = xml_decl.declaration(text) orelse xml_decl.Declaration{};
                        const standalone: i8 = if (declared.standalone) |yes| @intFromBool(yes) else -1;
                        if (standalone == 0 and global_standalone == 1) global_standalone = 0;
                        if (standalone < 0) global_standalone = -1;
                        if (declared.version_len == 0) {
                            version_no_value = true;
                        } else {
                            const version = text[declared.version_start..][0..declared.version_len];
                            if (version_len) |len| {
                                if (!std.mem.eql(u8, version_buffer[0..len], version)) version_no_value = true;
                            } else {
                                if (version.len > version_buffer.len) return error.TextCapacity;
                                @memcpy(version_buffer[0..version.len], version);
                                version_len = version.len;
                            }
                        }
                        if (alone) kept_declaration = declared.len;
                        try out.add(text[if (alone) 0 else declared.len..]);
                    }
                    if (kept_declaration != 0) return any;
                    const version: ?[]const u8 = if (!version_no_value and version_len != null) version_buffer[0..version_len.?] else null;
                    if ((version != null and !std.mem.eql(u8, version.?, "1.0")) or global_standalone != -1) {
                        var header_buffer: [128]u8 = undefined;
                        var header: P.Out = .{ .bytes = &header_buffer };
                        try header.add("<?xml version=\"");
                        try header.add(version orelse "1.0");
                        try header.byte('"');
                        if (global_standalone == 1) try header.add(" standalone=\"yes\"");
                        if (global_standalone == 0) try header.add(" standalone=\"no\"");
                        try header.add("?>");
                        const length = header.len;
                        const body_end = out.len;
                        try out.add(header_buffer[0..length]);
                        std.mem.copyBackwards(u8, out.bytes[start + length .. body_end + length], out.bytes[start..body_end]);
                        @memcpy(out.bytes[start..][0..length], header_buffer[0..length]);
                    }
                    return any;
                },
                .xmlcomment => {
                    const cell = try heldEval(ctx, n.b, result, evaluating);
                    if (cell == .null_value) return false;
                    // xmltext(text) shares the node: its text, escaped.
                    var called: [16]u8 = undefined;
                    if (types.same(try identText(ctx, n.name, &called), "xmltext")) {
                        try P.specialChars(cell.text.slice(), out);
                        return true;
                    }
                    try P.comment(cell.text.slice(), out);
                    return true;
                },
                .xmlpi => {
                    const target = try identText(ctx, node(ctx, n.b).name, &name_buffer);
                    const content_id = node(ctx, n.b).next;
                    var content: ?[]const u8 = null;
                    var cell: V.Cell = .null_value;
                    if (content_id != none) {
                        cell = try heldEval(ctx, content_id, result, evaluating);
                        if (cell == .null_value) {
                            // The target is still checked (2200T).
                            if (types.keyword(target, "xml")) return invalidPi(ctx, true);
                            return false;
                        }
                        content = cell.text.slice();
                    }
                    P.processingInstruction(target, content, out) catch |err| {
                        if (err == error.InvalidXmlProcessingInstruction) return invalidPi(ctx, types.keyword(target, "xml"));
                        return err;
                    };
                    return true;
                },
                .xmlroot => {
                    const cell = try heldEval(ctx, n.b, result, evaluating);
                    var version: ?[]const u8 = null;
                    var version_cell: V.Cell = .null_value;
                    if (n.integer & 1 != 0) {
                        version_cell = try heldEval(ctx, node(ctx, n.b).next, result, evaluating);
                        if (version_cell != .null_value) version = version_cell.text.slice();
                    }
                    if (cell == .null_value) return false;
                    const standalone: ?bool = switch ((n.integer >> 1) & 3) {
                        1 => true,
                        2 => false,
                        // STANDALONE omitted keeps the original's (xmlroot).
                        0 => if (xml_decl.declaration(cell.xml.slice())) |declared| declared.standalone else null,
                        else => null,
                    };
                    try P.root(cell.xml.slice(), version, standalone, out);
                    return true;
                },
                else => return error.UnsupportedStatement,
            }
        }

        /// xmlpi's 2200T with its DETAIL (the target named xml, or "?>"
        /// in the content).
        noinline fn invalidPi(ctx: *const E.Context, target_xml: bool) Error {
            const err = error.InvalidXmlProcessingInstruction;
            if (ctx.session.report) |report| {
                const builder = report.begin(err).message("invalid XML processing instruction", .{});
                if (target_xml) {
                    _ = builder.detail("XML processing instruction target name cannot be \"xml\".", .{});
                } else _ = builder.detail("XML processing instruction cannot contain \"?>\".", .{});
            }
            return err;
        }

        /// XMLAGG: the concatenation of the non-NULL inputs.
        pub fn xmlAggregate(cells: []const V.Cell, handles: []const u32, session: *const value.Session) Error!V.Cell {
            if (handles.len == 0) return .null_value;
            var result: Io.Growing = undefined;
            result.init(session);
            for (handles) |handle| {
                session.checkpoint() catch |err| {
                    result.discard();
                    return err;
                };
                result.out.add(cells[handle].xml.slice()) catch |err| return result.failure(err);
            }
            return .{ .xml = try result.finish(session) };
        }

        fn rangeCell(range: *const R.Range) Error!V.Cell {
            var text: V.Text = .{};
            try R.encode(range, &text);
            return .{ .range = text };
        }

        /// int4multirange(r1, r2, ...): not strict; one NULL argument gives
        /// NULL, a NULL among several is 22004.
        fn construct(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            const range_type = multirange.rangeOf(types.dataTypeOf(n.ty)).?;
            // A cell, or out of line when longer (round 18, types lane).
            var builder = Io.MultirangeBuilder.init(range_type);
            errdefer builder.discard();
            if (n.integer == multirange.variadic_count) {
                // multirange_constructor2 over a VARIADIC array (strict).
                const array = try E.eval(ctx, n.b);
                if (array == .null_value) return .null_value;
                var reader = V.Arrays.Reader.init(array.array.slice());
                var element: V.Cell = undefined;
                while (reader.next(&element)) {
                    if (element == .null_value) {
                        if (ctx.session.report) |report| _ = report.begin(error.NullValueNotAllowed).message("multirange values cannot contain null members", .{});
                        return error.NullValueNotAllowed;
                    }
                    const range = R.decode(element.range.slice());
                    try builder.add(&range, ctx.session);
                }
                return .{ .multirange = try builder.finish(ctx.session) };
            }
            var item = n.b;
            while (item != none) : (item = node(ctx, item).next) {
                const cell = try E.eval(ctx, item);
                if (cell == .null_value) {
                    builder.discard();
                    return if (n.integer == 1) .null_value else error.NullValueNotAllowed;
                }
                const range = R.decode(cell.range.slice());
                try builder.add(&range, ctx.session);
            }
            return .{ .multirange = try builder.finish(ctx.session) };
        }

        /// The ranges of a multirange as an array of its range type (unnest).
        /// A multirange longer than a cell (round 18, types lane) gives an
        /// array out of line in the statement value region.
        pub fn rangesArray(cell: *const V.Cell, session: *const value.Session) Error!V.Cell {
            const bytes = cell.multirange.slice();
            const total = M.count(bytes);
            var result: V.Text = .{};
            var writer = try V.Arrays.Writer.beginIn(&result, &.{ .element = M.rangeType(bytes), .ndim = if (total == 0) 0 else 1, .dims = .{ @intCast(total), 0, 0, 0, 0, 0 } }, Io.spillRegion(session));
            var it = M.iterate(bytes);
            while (it.nextBytes()) |raw| {
                const range_cell: V.Cell = .{ .range = V.Text.fromValueBytes(raw) };
                try writer.append(&range_cell);
            }
            try writer.finish(Io.outOfLineLimit(session));
            return .{ .array = result };
        }

        /// range_agg / range_intersect_agg over the collected non-NULL inputs.
        pub fn rangeAggregate(cells: []const V.Cell, handles: []const u32, unite: bool, result: types.Type, session: *const value.Session) Error!V.Cell {
            if (handles.len == 0) return .null_value;
            var set: V.Text = .{};
            var scratch: V.Text = .{};
            var next: V.Text = .{};
            if (types.isRange(result)) {
                // range_intersect_agg(anyrange): a range.
                var acc = R.decode(cells[handles[0]].range.slice());
                for (handles[1..]) |handle| {
                    try session.checkpoint();
                    const range = R.decode(cells[handle].range.slice());
                    acc = try R.intersect(&acc, &range);
                }
                return rangeCell(&acc);
            }
            const range_type = multirange.rangeOf(types.dataTypeOf(result)).?;
            const first = &cells[handles[0]];
            if (first.* == .range) {
                M.empty(range_type, &set);
                for (handles) |handle| {
                    try session.checkpoint();
                    const range = R.decode(cells[handle].range.slice());
                    try M.add(&set, &range, &scratch);
                }
                return .{ .multirange = set };
            }
            const bytes = first.multirange.slice();
            if (bytes.len > set.bytes.len) return error.TextCapacity;
            @memcpy(set.bytes[0..bytes.len], bytes);
            set.len = bytes.len;
            for (handles[1..]) |handle| {
                try session.checkpoint();
                const other = cells[handle].multirange.slice();
                if (unite) try M.unite(set.slice(), other, &next, &scratch) else try M.intersect(set.slice(), other, &next, &scratch);
                set = next;
            }
            return .{ .multirange = set };
        }

        /// Multirange operators over non-NULL operands (bound signatures).
        fn multirangeOperator(op: ast.Op, a: *const V.Cell, b: *const V.Cell) Error!V.Cell {
            var out: V.Text = .{};
            var scratch: V.Text = .{};
            switch (op) {
                .add, .sub, .mul => {
                    const x = a.multirange.slice();
                    const y = b.multirange.slice();
                    switch (op) {
                        .add => try M.unite(x, y, &out, &scratch),
                        .sub => try M.subtract(x, y, &out, &scratch),
                        else => try M.intersect(x, y, &out, &scratch),
                    }
                    return .{ .multirange = out };
                },
                .contains, .contained => {
                    const outer = if (op == .contains) a else b;
                    const inner = if (op == .contains) b else a;
                    if (outer.* == .range) {
                        // range @> multirange: the span must fit.
                        const range = R.decode(outer.range.slice());
                        const span = M.span(inner.multirange.slice());
                        return .{ .boolean = R.contains(&range, &span) };
                    }
                    const set = outer.multirange.slice();
                    return .{ .boolean = switch (inner.*) {
                        .multirange => M.containsMultirange(set, inner.multirange.slice()),
                        .range => M.containsRange(set, &R.decode(inner.range.slice())),
                        else => M.containsElement(set, inner),
                    } };
                },
                else => {},
            }
            // Span-based: && (any pair), << >> &< &> -|-.
            const x = if (a.* == .multirange) M.span(a.multirange.slice()) else R.decode(a.range.slice());
            const y = if (b.* == .multirange) M.span(b.multirange.slice()) else R.decode(b.range.slice());
            return .{ .boolean = switch (op) {
                .overlap => blk: {
                    if (a.* == .multirange and b.* == .multirange) break :blk M.overlapsMultirange(a.multirange.slice(), b.multirange.slice());
                    if (a.* == .multirange) break :blk M.overlapsRange(a.multirange.slice(), &y);
                    break :blk M.overlapsRange(b.multirange.slice(), &x);
                },
                .shift_left => R.before(&x, &y),
                .shift_right => R.before(&y, &x),
                .over_left => R.overLeft(&x, &y),
                .over_right => R.overRight(&x, &y),
                .adjacent => try R.adjacent(&x, &y),
                else => return error.UndefinedFunction,
            } };
        }

        fn kind(cell: *const V.Cell) ?geometry.Kind {
            return if (cell.* == .geo) geometry.kindOf(cell.geo.slice()) else null;
        }

        /// The geometric functions (geo_call).
        fn geometryCall(ctx: *const E.Context, which: ast.GeoFn, args: *const Args) Error!V.Cell {
            const a = &args.cells[0];
            const b = &args.cells[1];
            var build: Io.GeoBuild = undefined;
            build.init(ctx.session);
            const out = &build.out;
            const bytes: []const u8 = if (a.* == .geo) a.geo.slice() else &.{};
            switch (which) {
                .area => {
                    if (kind(a) == .circle) return .{ .float8 = try geometry.circleArea(geometry.circle(bytes)) };
                    return if (try geometry.pathArea(bytes)) |area| .{ .float8 = area } else .null_value;
                },
                .center => return .{ .point = geometry.circle(bytes).center },
                .length => {
                    if (kind(a) == .lseg) {
                        const segment = geometry.lseg(bytes);
                        return .{ .float8 = try geometry.distance(segment.a, segment.b) };
                    }
                    return .{ .float8 = try geometry.pathLength(bytes) };
                },
                .npoints => return .{ .integer = @intCast(geometry.count(bytes)) },
                .radius => return .{ .float8 = geometry.circle(bytes).radius },
                .diameter => return .{ .float8 = try geometry.times(geometry.circle(bytes).radius, 2.0) },
                .isclosed => return .{ .boolean = geometry.closed(bytes) },
                .isopen => return .{ .boolean = !geometry.closed(bytes) },
                .pclose, .popen => {
                    try out.beginPoints(.path, which == .pclose, geometry.count(bytes));
                    for (0..geometry.count(bytes)) |i| try out.point(geometry.pointAt(bytes, i));
                    return build.finish(ctx.session);
                },
                .slope => return .{ .float8 = try geometry.slope(a.point, b.point) },
                .diagonal => {
                    try geometry.writeLseg(out, .{ .a = a.box.high, .b = a.box.low });
                    return build.finish(ctx.session);
                },
                .bound_box => return .{ .box = .{
                    .high = .{ .x = @max(a.box.high.x, b.box.high.x), .y = @max(a.box.high.y, b.box.high.y) },
                    .low = .{ .x = @min(a.box.low.x, b.box.low.x), .y = @min(a.box.low.y, b.box.low.y) },
                } },
                .box => return E.cast(a.*, if (a.* == .point) .point else if (kind(a) == .circle) .circle else .polygon, .box, -1, ctx.session),
                .circle => {
                    if (args.count == 2) {
                        try geometry.writeCircle(out, .{ .center = a.point, .radius = b.float8 });
                        return build.finish(ctx.session);
                    }
                    return E.cast(a.*, if (a.* == .box) .box else .polygon, .circle, -1, ctx.session);
                },
                .line => {
                    const value_line = geometry.lineFromPoints(a.point, b.point) catch |err|
                        return described(ctx, err, error.InvalidParameterValue, "invalid line specification: must be two distinct points");
                    try geometry.writeLine(out, value_line);
                    return build.finish(ctx.session);
                },
                .lseg => {
                    if (args.count == 2) {
                        try geometry.writeLseg(out, .{ .a = a.point, .b = b.point });
                    } else try geometry.writeLseg(out, .{ .a = a.box.high, .b = a.box.low });
                    return build.finish(ctx.session);
                },
                .path => {
                    try geometry.repoint(bytes, .path, out);
                    return build.finish(ctx.session);
                },
                .polygon => {
                    if (args.count == 2) {
                        geometry.circlePolygon(a.integer, geometry.circle(b.geo.slice()), out) catch |err| {
                            if (err == error.UnsupportedStatement) return described(ctx, err, err, "cannot convert circle with radius zero to polygon");
                            return described(ctx, err, error.InvalidParameterValue, "must request at least 2 points");
                        };
                        return build.finish(ctx.session);
                    }
                    return E.cast(a.*, if (a.* == .box) .box else if (kind(a) == .circle) .circle else .path, .polygon, -1, ctx.session);
                },
                .point => return E.cast(a.*, if (a.* == .box) .box else switch (kind(a).?) {
                    .circle => .circle,
                    .lseg => .lseg,
                    else => .polygon,
                }, .point, -1, ctx.session),
                .ishorizontal, .isvertical => {
                    const horizontal = which == .ishorizontal;
                    if (args.count == 2) return .{ .boolean = if (horizontal) geometry.fpEq(a.point.y, b.point.y) else geometry.fpEq(a.point.x, b.point.x) };
                    if (kind(a) == .line) {
                        const coefficients = geometry.line(bytes);
                        return .{ .boolean = geometry.fpZero(if (horizontal) coefficients.a else coefficients.b) };
                    }
                    const segment = geometry.lseg(bytes);
                    return .{ .boolean = if (horizontal) geometry.fpEq(segment.a.y, segment.b.y) else geometry.fpEq(segment.a.x, segment.b.x) };
                },
                .isparallel, .isperp => {
                    const parallel = which == .isparallel;
                    if (kind(a) == .line) {
                        const l1 = geometry.line(bytes);
                        const l2 = geometry.line(b.geo.slice());
                        return .{ .boolean = if (parallel) try geometry.lineParallel(l1, l2) else try geometry.linePerpendicular(l1, l2) };
                    }
                    const s1 = geometry.lseg(bytes);
                    const s2 = geometry.lseg(b.geo.slice());
                    return .{ .boolean = if (parallel) try geometry.lsegParallel(s1, s2) else try geometry.lsegPerpendicular(s1, s2) };
                },
                .pt_contained_circle => return geoOps(ctx, .pt_contained_circle, args),
                .pt_contained_poly => return geoOps(ctx, .pt_contained_poly, args),
            }
        }

        /// network.c's messages for the inet / macaddr operators.
        noinline fn networkFailure(ctx: *const E.Context, err: Error, op: ast.Op, a: *const V.Cell) Error {
            const report = ctx.session.report orelse return err;
            if (report.describes(err)) return err;
            if (a.* != .inet) return err;
            switch (err) {
                error.NumericValueOutOfRange => _ = report.begin(err).message("result is out of range", .{}),
                error.InvalidParameterValue => _ = report.begin(err).message("{s}", .{switch (op) {
                    .bit_and => "cannot AND inet values of different sizes",
                    .bit_or => "cannot OR inet values of different sizes",
                    else => "cannot subtract inet values of different sizes",
                }}),
                else => {},
            }
            return err;
        }

        /// `err`, with PostgreSQL's message when it is `which`.

        fn described(ctx: *const E.Context, err: Error, which: Error, comptime message: []const u8) Error {
            if (err == which) if (ctx.session.report) |report| {
                _ = report.begin(err).message(message, .{});
            };
            return err;
        }

        /// A geo_ops.c support function (an operator, or one called by
        /// name) over non-NULL arguments of its signature.
        fn geoOps(ctx: *const E.Context, which: geo_ops.Fn, args: *const Args) Error!V.Cell {
            const signature = geo_ops.signature(which);
            var in: [2]geo_ops.Arg = undefined;
            for (0..signature.arity) |i| in[i] = switch (args.cells[i]) {
                .point => |p| .{ .point = p },
                .box => |b| .{ .box = b },
                .geo => |*t| .{ .geo = t.slice() },
                else => return error.UnsupportedStatement,
            };
            var build: Io.GeoBuild = undefined;
            build.init(ctx.session);
            const result = geo_ops.evaluate(which, in[0..signature.arity], &build.out) catch |err| {
                if (err == error.NumericValueOutOfRange) if (ctx.session.report) |report| {
                    _ = report.begin(err).message("value out of range: {s}", .{if (geo_ops.underflow) "underflow" else "overflow"});
                };
                return err;
            };
            return switch (result) {
                .null_value => .null_value,
                .boolean => |v| .{ .boolean = v },
                .float8 => |v| .{ .float8 = v },
                .int4 => |v| .{ .integer = v },
                .point => |v| .{ .point = v },
                .box => |v| .{ .box = v },
                .written => build.finish(ctx.session),
            };
        }

        /// Operators over non-NULL operands.
        fn operator(op: ast.Op, a: *const V.Cell, b: *const V.Cell, count: usize, result: types.Type) Error!V.Cell {
            _ = result;
            switch (a.*) {
                .inet => |*left| switch (op) {
                    .add => return .{ .inet = try network.add(left, b.integer) },
                    .sub => {
                        if (b.* == .inet) return .{ .integer = try network.difference(left, &b.inet) };
                        // inet - int8: internal_inetpl(ip, -addend).
                        return .{ .inet = try network.add(left, -%b.integer) };
                    },
                    .bit_and => return .{ .inet = try network.bitwise(.both, left, &b.inet) },
                    .bit_or => return .{ .inet = try network.bitwise(.either, left, &b.inet) },
                    .bit_not => return .{ .inet = try network.bitwise(.not, left, left) },
                    else => return error.UndefinedFunction,
                },
                .integer => |addend| {
                    // int8 + inet.
                    if (op != .add or count != 2) return error.UndefinedFunction;
                    return .{ .inet = try network.add(&b.inet, addend) };
                },
                .macaddr => |left| {
                    var out: network.Mac = undefined;
                    for (&out, 0..) |*byte, index| byte.* = switch (op) {
                        .bit_and => left[index] & b.macaddr[index],
                        .bit_or => left[index] | b.macaddr[index],
                        .bit_not => ~left[index],
                        else => return error.UndefinedFunction,
                    };
                    return .{ .macaddr = out };
                },
                .macaddr8 => |left| {
                    var out: network.Mac8 = undefined;
                    for (&out, 0..) |*byte, index| byte.* = switch (op) {
                        .bit_and => left[index] & b.macaddr8[index],
                        .bit_or => left[index] | b.macaddr8[index],
                        .bit_not => ~left[index],
                        else => return error.UndefinedFunction,
                    };
                    return .{ .macaddr8 = out };
                },
                else => return error.UndefinedFunction,
            }
        }
    };
}
