//! PostgreSQL's *send functions (Layer 0): the binary form of a value, as
//! the wire protocol's binary results and record_send(record) return it.
//! pg_types.sig (the wire layer) documents each type's layout.

const std = @import("std");
const types = @import("types.sig");
const value_module = @import("value.sig");
const record_module = @import("record.sig");
const catalog_objects = @import("catalog_objects.sig");

pub const Error = types.Error || error{ BufferTooSmall, UnsupportedBinaryType, ProtocolViolation, InvalidBinaryRepresentation };

fn put(out: []u8, at: *usize, bytes: []const u8) Error!void {
    if (bytes.len > out.len - at.*) return error.BufferTooSmall;
    @memcpy(out[at.*..][0..bytes.len], bytes);
    at.* += bytes.len;
}

fn putInt(comptime T: type, out: []u8, at: *usize, value: T) Error!void {
    if (out.len - at.* < @sizeOf(T)) return error.BufferTooSmall;
    std.mem.writeInt(T, out[at.*..][0..@sizeOf(T)], value, .big);
    at.* += @sizeOf(T);
}

/// `Io`: value.sig's Io(config).
pub fn Send(comptime Io: type) type {
    const Cell = Io.Cell;
    const N = Io.Numerics;
    const DataType = types.DataType;
    const Session = Io.SessionValues;
    return struct {
        /// Whether `cell` is kept out of line (value-heap lane): its text
        /// can be longer than Io.format_bytes and formats into the output.
        pub fn outOfLine(cell: *const Cell) bool {
            if (comptime !@hasDecl(Io.Text, "indirect")) return false;
            return (cell.* == .array and cell.array.indirect()) or (cell.* == .text and cell.text.indirect()) or
                (cell.* == .bpchar and cell.bpchar.indirect()) or (cell.* == .xml and cell.xml.indirect()) or
                (cell.* == .jsonb and cell.jsonb.indirect()) or (cell.* == .bytea and cell.bytea.indirect()) or
                (cell.* == .tsvector and cell.tsvector.indirect()) or (cell.* == .tsquery and cell.tsquery.indirect()) or
                (cell.* == .geo and cell.geo.indirect()) or
                (cell.* == .numeric and cell.numeric.long);
        }

        /// A value's output failed: an error it described (a row whose type
        /// was altered since) is the statement's; anything else means the
        /// text did not fit.
        pub fn outputError(session: *const Session, err: anyerror) error{ BufferTooSmall, TypeMismatch } {
            if (err == error.TypeMismatch) if (session.report) |report| if (report.describes(err)) return error.TypeMismatch;
            return error.BufferTooSmall;
        }

        pub fn sendText(cell: *const Cell, session: *const Session, out: []u8) Error!usize {
            // Out-of-line values format straight into the output: jsonb
            // renders and bytea hex-encodes there.
            if (outOfLine(cell)) return (Io.format(cell, false, session, out) catch |err| return outputError(session, err)).len;
            var buffer: [Io.format_bytes]u8 = undefined;
            const text = Io.format(cell, false, session, &buffer) catch |err| return outputError(session, err);
            var at: usize = 0;
            try put(out, &at, text);
            return at;
        }

        pub fn binaryIntegerBytes(data_type: DataType) usize {
            return switch (data_type) {
                .smallint => 2,
                .integer32, .oid, .xid => 4,
                else => 8,
            };
        }

        /// The caller reserves binaryIntegerBytes(data_type) bytes first.
        pub inline fn writeBinaryInteger(data_type: DataType, value: i64, out: []u8) void {
            switch (data_type) {
                .smallint => std.mem.writeInt(i16, out[0..2], @intCast(value), .big),
                .integer32 => std.mem.writeInt(i32, out[0..4], @intCast(value), .big),
                .oid, .xid => std.mem.writeInt(u32, out[0..4], @intCast(value), .big),
                else => std.mem.writeInt(i64, out[0..8], value, .big),
            }
        }

        pub fn sendBinary(cell: *const Cell, data_type: DataType, session: *const Session, out: []u8) Error!usize {
            var at: usize = 0;
            switch (cell.*) {
                .null_value => {},
                .integer => |value| {
                    at = binaryIntegerBytes(data_type);
                    if (at > out.len) return error.BufferTooSmall;
                    writeBinaryInteger(data_type, value, out);
                },
                .boolean => |value| try put(out, &at, &.{@intFromBool(value)}),
                .text => |*value| {
                    // jsonpath_send: version 1, then the text (B11).
                    if (data_type == .jsonpath) try put(out, &at, &.{1});
                    try put(out, &at, value.slice());
                },
                .float4 => |value| try putInt(u32, out, &at, @bitCast(value)),
                .float8 => |value| try putInt(u64, out, &at, @bitCast(value)),
                .numeric => |*value| if (value.long) {
                    // numeric_send for a long value: every base-10000 digit,
                    // most significant first (ndigits is read as uint16).
                    const groups = N.Groups.of(value);
                    const count = groups.count();
                    try putInt(u16, out, &at, @intCast(count));
                    try putInt(i16, out, &at, @intCast(groups.weight));
                    try putInt(u16, out, &at, if (value.negative) 0x4000 else 0);
                    try putInt(u16, out, &at, value.dscale);
                    if (out.len - at < count * 2) return error.BufferTooSmall;
                    for (0..count) |index| try putInt(u16, out, &at, groups.group(index));
                } else {
                    const groups = N.toBase10000(value);
                    try putInt(i16, out, &at, @intCast(groups.ndigits));
                    try putInt(i16, out, &at, groups.weight);
                    const sign: u16 = switch (value.special) {
                        .nan => 0xc000,
                        .pinf => 0xd000,
                        .ninf => 0xf000,
                        .finite => if (value.negative) 0x4000 else 0,
                    };
                    try putInt(u16, out, &at, sign);
                    try putInt(u16, out, &at, value.dscale);
                    for (groups.digits[0..groups.ndigits]) |group| try putInt(u16, out, &at, group);
                },
                .date => |value| try putInt(i32, out, &at, value),
                .timestamp, .timestamptz => |value| try putInt(i64, out, &at, value),
                .interval => |value| {
                    try putInt(i64, out, &at, value.us);
                    try putInt(i32, out, &at, value.days);
                    try putInt(i32, out, &at, value.months);
                },
                .jsonb => {
                    try put(out, &at, &.{1});
                    at += try sendText(cell, session, out[at..]);
                },
                .bpchar => |*value| try put(out, &at, value.slice()),
                .uuid => |*value| try put(out, &at, value),
                .bytea => |*value| try put(out, &at, value.slice()),
                .time => |value| try putInt(i64, out, &at, value),
                .timetz => |value| {
                    try putInt(i64, out, &at, value.us);
                    try putInt(i32, out, &at, value.zone);
                },
                .bits => |*value| {
                    try putInt(i32, out, &at, @intCast(value.len));
                    try put(out, &at, value.slice());
                },
                .money => |value| try putInt(i64, out, &at, value),
                .pg_lsn, .xid8 => |value| try putInt(u64, out, &at, value),
                // tidsend: the block number, then the line pointer.
                .tid => |value| {
                    try putInt(u32, out, &at, @truncate(value >> 16));
                    try putInt(u16, out, &at, @truncate(value));
                },
                .inet => |*value| {
                    const size: u8 = if (value.family == 4) 4 else 16;
                    try put(out, &at, &.{ if (value.family == 4) 2 else 3, value.bits, @intFromBool(value.cidr), size });
                    try put(out, &at, value.address[0..size]);
                },
                .macaddr => |*value| try put(out, &at, value),
                .macaddr8 => |*value| try put(out, &at, value),
                .multirange => |*value| {
                    const MR = Io.Multiranges;
                    try putInt(i32, out, &at, @intCast(MR.count(value.slice())));
                    var it = MR.iterate(value.slice());
                    const range_type = MR.rangeType(value.slice());
                    while (it.nextBytes()) |raw| {
                        if (out.len - at < 4) return error.BufferTooSmall;
                        const range_cell: Cell = .{ .range = Io.Text.fromValueBytes(raw) };
                        const size = try sendBinary(&range_cell, range_type, session, out[at + 4 ..]);
                        try putInt(i32, out, &at, @intCast(size));
                        at += size;
                    }
                },
                // lseg/line/circle: their float8 words; path: closed byte,
                // int32 count, points; polygon: int32 count, points.
                .geo => |*value| {
                    const bytes = value.slice();
                    const G = Io.Geometry;
                    switch (G.kindOf(bytes)) {
                        .lseg, .line, .circle => {
                            const words: usize = if (G.kindOf(bytes) == .lseg) 4 else 3;
                            for (0..words) |index| try putInt(u64, out, &at, @bitCast(G.word(bytes, index)));
                        },
                        .path, .polygon => {
                            if (G.kindOf(bytes) == .path) try put(out, &at, &.{@intFromBool(G.closed(bytes))});
                            try putInt(i32, out, &at, @intCast(G.count(bytes)));
                            for (0..G.count(bytes)) |index| {
                                const p = G.pointAt(bytes, index);
                                try putInt(u64, out, &at, @bitCast(p.x));
                                try putInt(u64, out, &at, @bitCast(p.y));
                            }
                        },
                    }
                },
                .xml => at += try sendText(cell, session, out),
                // regtypesend is oidsend.
                .regtype, .regproc => |value| try putInt(u32, out, &at, value),
                .pg_internal_char => |value| try put(out, &at, &.{value}),
                // tsvectorsend / tsquerysend (B11 wave 7, U-37).
                .tsvector => |*value| at += try Io.TextSearch.vectorSend(value.slice(), out[at..]),
                .tsquery => |*value| at += try Io.TextSearch.querySend(value.slice(), out[at..]),
                .point => |value| {
                    try putInt(u64, out, &at, @bitCast(value.x));
                    try putInt(u64, out, &at, @bitCast(value.y));
                },
                .box => |value| for ([_]f64{ value.high.x, value.high.y, value.low.x, value.low.y }) |coordinate| try putInt(u64, out, &at, @bitCast(coordinate)),
                .range => |*span| {
                    const value = Io.Ranges.decode(span.slice());
                    try put(out, &at, &.{span.bytes[1]});
                    for ([_]*const @TypeOf(value.lower){ &value.lower, &value.upper }) |bound| {
                        if (value.empty or bound.infinite) continue;
                        if (out.len - at < 4) return error.BufferTooSmall;
                        const size = try sendBinary(&bound.value, value.subtype, session, out[at + 4 ..]);
                        try putInt(i32, out, &at, @intCast(size));
                        at += size;
                    }
                },
                // enum_send (domains lane): the label's bytes.
                .enum_value => at = (Io.format(cell, false, session, out) catch return error.UnsupportedBinaryType).len,
                // record_send (B11 wave 5, composite lane): the field count,
                // then each field's type OID, length (-1 NULL) and binary.
                .record => |*fields| {
                    var fresh: Io.Text = .{};
                    const bytes = try Io.currentRecord(fields.slice(), session, &fresh);
                    // A named type's columns have the types it gives them
                    // (a domain, an enum, a composite type).
                    const oid = record_module.typeOid(bytes);
                    var columns: catalog_objects.CompositeFields = .{ .bytes = if (oid == types.record_oid) "" else value_module.compositeLayout(session, oid) orelse "" };
                    try putInt(i32, out, &at, @intCast(Io.Records.count(bytes)));
                    var reader = Io.Records.Reader.init(bytes);
                    var item: Io.Records.Field = .{};
                    while (reader.next(&item)) {
                        const column = columns.next();
                        const type_oid = if (column) |field| (if (field.domain != 0) field.domain else field.oid) else Io.typeInfo(item.data_type).oid;
                        try putInt(u32, out, &at, type_oid);
                        if (item.cell == .null_value) {
                            try putInt(i32, out, &at, -1);
                            continue;
                        }
                        if (out.len - at < 4) return error.BufferTooSmall;
                        const size = try sendBinary(&item.cell, item.data_type, session, out[at + 4 ..]);
                        try putInt(i32, out, &at, @intCast(size));
                        at += size;
                    }
                },
                .array => |*items| {
                    const element = Io.elementData(data_type) orelse return error.UnsupportedBinaryType;
                    const shape = Io.Arrays.shape(items.slice());
                    try putInt(i32, out, &at, @intCast(shape.ndim));
                    try putInt(i32, out, &at, @intFromBool(shape.has_nulls));
                    try putInt(u32, out, &at, Io.typeInfo(element).oid);
                    for (0..shape.ndim) |dim| {
                        try putInt(i32, out, &at, @intCast(shape.dims[dim]));
                        try putInt(i32, out, &at, shape.lbounds[dim]);
                    }
                    var reader = Io.Arrays.Reader.init(items.slice());
                    var item: Cell = undefined;
                    while (reader.next(&item)) {
                        if (item == .null_value) {
                            try putInt(i32, out, &at, -1);
                            continue;
                        }
                        if (out.len - at < 4) return error.BufferTooSmall;
                        const size = try sendBinary(&item, element, session, out[at + 4 ..]);
                        try putInt(i32, out, &at, @intCast(size));
                        at += size;
                    }
                },
            }
            return at;
        }
    };
}
