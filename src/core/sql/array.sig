//! PostgreSQL arrays (Layer 0), after arrayfuncs.c.
//!
//! An array lives inline in one cell, or (value-heap lane) out of line when
//! it is longer: built in the statement value region (Writer.beginIn) and
//! stored in the value heap. Catalog queries can stage larger arrays in
//! caller-owned query and result storage. All use this layout:
//!   [0] element DataType ordinal, [1] ndim (0..6), [2] flags (bit 0: some
//!   element is NULL), [3] 0, then ndim x {dim u32, lbound i32} (native
//!   byte order), then every element in row-major order: 0 for NULL, or 1
//!   and the element payload (fixed width for scalar types, a length prefix
//!   for text-like values and bit strings). In text arrays, markers above
//!   1 represent canonical catalog setting values.
//! A zero-dimensional array is the empty array '{}'. Nested arrays are
//! multi-dimensional arrays of the same element type; there are no arrays
//! of arrays. The element payload is an in-memory encoding: durable change
//! records and the wire use their own portable forms.
//!
//! Ordering is array_cmp: element by element (two NULLs are equal and NULL
//! sorts after every value), then fewer elements first, then fewer
//! dimensions, then smaller dimensions and lower bounds. Equality (array_eq)
//! is ordering equality, and hashing is consistent with it.
const std = @import("std");
const types = @import("types.sig");
const numeric = @import("numeric.sig");
const role_defaults = @import("role_defaults.sig");
const Error = types.Error;
const DataType = types.DataType;

/// MAXDIM.
pub const max_dims: usize = 6;
/// Ast.Pool.limit_what for too many subscripts (compared by address):
/// PostgreSQL's "number of array dimensions (n) exceeds the maximum".
pub const dimensions_limit_what: []const u8 = "array dimensions";
const header_bytes: usize = 4;

/// Header byte 3 of an int2vector / oidvector (B11 wave 6, catalog lane):
/// a one-dimensional array with lower bound 0 that prints as its elements
/// separated by spaces (int2vectorout / oidvectorout). Every other array
/// leaves the byte 0; casting a vector to an array clears it.
pub fn isVector(bytes: []const u8) bool {
    return bytes.len >= header_bytes and bytes[3] & 1 != 0;
}

pub fn markVector(bytes: []u8, vector: bool) void {
    if (bytes.len >= header_bytes) bytes[3] = @intFromBool(vector);
}

pub const Shape = struct {
    element: DataType = .integer,
    ndim: usize = 0,
    dims: [max_dims]u32 = @splat(0),
    lbounds: [max_dims]i32 = @splat(1),
    has_nulls: bool = false,

    /// Number of elements (0 for the empty array).
    pub fn count(self: *const Shape) usize {
        if (self.ndim == 0) return 0;
        var total: usize = 1;
        for (self.dims[0..self.ndim]) |dim| total *= dim;
        return total;
    }

    /// The checked element count of a shape being built: 54000 when it
    /// cannot be represented (ArrayGetNItems), 22P02 for a negative upper
    /// bound below the lower bound.
    pub fn checkedCount(self: *const Shape) Error!usize {
        if (self.ndim == 0) return 0;
        var total: u64 = 1;
        for (self.dims[0..self.ndim]) |dim| {
            const product = @mulWithOverflow(total, @as(u64, dim));
            if (product[1] != 0 or product[0] > 0x7ffffff) return error.ProgramLimitExceeded;
            total = product[0];
        }
        for (self.dims[0..self.ndim], self.lbounds[0..self.ndim]) |dim, lbound| {
            // ArrayCheckBounds: lbound + dim - 1 must not overflow int4.
            if (@as(i64, lbound) + @as(i64, dim) - 1 > 2147483647) return error.ProgramLimitExceeded;
        }
        return @intCast(total);
    }

    pub fn upper(self: *const Shape, dim: usize) i64 {
        return @as(i64, self.lbounds[dim]) + @as(i64, self.dims[dim]) - 1;
    }
};

/// The subscript layout of an array_subscript call (its node `integer`):
/// the count in bits 32.., and three bits per subscript at 3 * index:
/// `slice` (written with a colon), `lower` and `upper` present. Its
/// arguments are the base and then, per subscript, the lower expression
/// (the index of a non-slice subscript) and the upper expression, each only
/// when present.
pub const Subscripts = struct {
    count: usize = 0,
    flags: [max_dims]u3 = @splat(0),

    pub const slice_flag: u3 = 1;
    pub const lower_flag: u3 = 2;
    pub const upper_flag: u3 = 4;

    pub fn encode(self: *const Subscripts) i64 {
        var word: i64 = @as(i64, @intCast(self.count)) << 32;
        for (self.flags[0..self.count], 0..) |flag, index| word |= @as(i64, flag) << @intCast(index * 3);
        return word;
    }

    pub fn decode(word: i64) Subscripts {
        var out: Subscripts = .{ .count = @intCast((word >> 32) & 7) };
        if (out.count > max_dims) out.count = max_dims;
        for (0..out.count) |index| out.flags[index] = @truncate(@as(u64, @bitCast(word)) >> @intCast(index * 3));
        return out;
    }

    /// Any subscript written as a slice makes the whole access a slice.
    pub fn slice(self: *const Subscripts) bool {
        for (self.flags[0..self.count]) |flag| if (flag & slice_flag != 0) return true;
        return false;
    }
};

fn Unsigned(comptime T: type) type {
    return switch (@sizeOf(T)) {
        1 => u8,
        2 => u16,
        4 => u32,
        8 => u64,
        else => @compileError("unsupported array integer"),
    };
}

pub fn Arrays(comptime V: type) type {
    return struct {
        const Cell = V.Cell;
        const Text = V.Text;
        pub const capacity: usize = @as(Text, .{}).bytes.len;

        pub fn shape(bytes: []const u8) Shape {
            var out: Shape = .{ .element = @enumFromInt(bytes[0]), .ndim = bytes[1], .has_nulls = bytes[2] & 1 != 0 };
            var at: usize = header_bytes;
            for (0..out.ndim) |dim| {
                out.dims[dim] = getInt(u32, bytes, &at);
                out.lbounds[dim] = getInt(i32, bytes, &at);
            }
            return out;
        }

        pub fn elementType(bytes: []const u8) DataType {
            return @enumFromInt(bytes[0]);
        }

        fn bodyStart(bytes: []const u8) usize {
            return header_bytes + @as(usize, bytes[1]) * 8;
        }

        /// Offset of the first element (B11 wave 4: item-wise rewrites).
        pub fn bodyOffset(bytes: []const u8) usize {
            return bodyStart(bytes);
        }

        /// The offset after `count` elements starting at `at`; `nulls` is
        /// set when one of them is NULL.
        pub fn skipElements(bytes: []const u8, at_in: usize, element: DataType, count: usize, nulls: *bool) usize {
            var at = at_in;
            for (0..count) |_| {
                const flag = bytes[at];
                at += 1;
                if (flag == 0) nulls.* = true;
                if (flag == 1) _ = decode(bytes, &at, element);
            }
            return at;
        }

        /// Compares two runs of `count` elements (array_cmp element order:
        /// NULL after every value, two NULLs equal).
        pub fn compareRuns(a: []const u8, a_at: usize, b: []const u8, b_at: usize, element: DataType, count: usize) i8 {
            var x: Reader = .{ .bytes = a, .element = element, .at = a_at, .total = count };
            var y: Reader = .{ .bytes = b, .element = element, .at = b_at, .total = count };
            var p: Cell = undefined;
            var q: Cell = undefined;
            while (x.next(&p) and y.next(&q)) {
                const p_null = p == .null_value;
                const q_null = q == .null_value;
                if (p_null and q_null) continue;
                if (p_null) return 1;
                if (q_null) return -1;
                const order = V.compare(&p, &q);
                if (order != 0) return order;
            }
            return 0;
        }

        pub fn writeHeader(out: []u8, layout: *const Shape) Error!usize {
            const len = header_bytes + layout.ndim * @as(usize, 8);
            if (len > out.len) return error.TextCapacity;
            out[0..4].* = .{ @intFromEnum(layout.element), @intCast(layout.ndim), 0, 0 };
            var at: usize = header_bytes;
            for (0..layout.ndim) |dim| {
                std.mem.writeInt(u32, out[at..][0..4], layout.dims[dim], .little);
                std.mem.writeInt(i32, out[at + 4 ..][0..4], layout.lbounds[dim], .little);
                at += 8;
            }
            return len;
        }

        /// The bytes an array, record or range payload is written into: a
        /// cell's inline bytes, or (value-heap lane) the free space of a
        /// statement value region, where running out is WorkspaceCapacity.
        pub const Out = struct {
            bytes: []u8,
            len: usize = 0,
            wide: bool = false,

            pub fn of(text: *Text) Out {
                return .{ .bytes = &text.bytes, .len = text.len };
            }

            pub fn slice(self: *const Out) []u8 {
                return self.bytes[0..self.len];
            }
        };

        fn put(out: *Out, bytes: []const u8) Error!void {
            if (bytes.len > out.bytes.len - out.len) return if (out.wide) error.WorkspaceCapacity else error.TextCapacity;
            @memcpy(out.bytes[out.len..][0..bytes.len], bytes);
            out.len += bytes.len;
        }

        /// Little-endian integer bytes by shifts (no array bit casts: the
        /// native SB0 compiler rejects them).
        fn putInt(out: *Out, comptime T: type, value: T) Error!void {
            const Bits = Unsigned(T);
            const bits: Bits = @bitCast(value);
            var raw: [@sizeOf(T)]u8 = undefined;
            for (0..@sizeOf(T)) |index| raw[index] = @truncate(bits >> @intCast(index * 8));
            try put(out, &raw);
        }

        fn getInt(comptime T: type, bytes: []const u8, at: *usize) T {
            const Bits = Unsigned(T);
            var bits: Bits = 0;
            for (0..@sizeOf(T)) |index| bits |= @as(Bits, bytes[at.* + index]) << @intCast(index * 8);
            at.* += @sizeOf(T);
            return @bitCast(bits);
        }

        /// Builds an array of `shape` into `out`; elements follow with
        /// append() in row-major order.
        ///
        /// begin() writes into the cell (TextCapacity beyond it). beginIn()
        /// with a statement value region (value-heap lane) writes straight
        /// into the region's free space instead, and finish() copies a
        /// result that fits a cell inline (giving the region bytes back) or
        /// keeps a longer one there out of line. A builder that evaluates
        /// an element while it writes brackets the evaluation with hold()
        /// and rejoin(), as value.Io.Growing does: a value the evaluation
        /// spills lands below the bytes written so far, not over them.
        pub const Writer = struct {
            out: *Text,
            buf: Out,
            element: DataType,
            expected: usize,
            written: usize = 0,
            region: ?*types.ValueBytes = null,
            start: usize = 0,

            pub fn begin(out: *Text, layout: *const Shape) Error!Writer {
                const total = try layout.checkedCount();
                out.len = try writeHeader(&out.bytes, layout);
                return .{ .out = out, .buf = Out.of(out), .element = layout.element, .expected = total };
            }

            /// begin() that may outgrow a cell into `region` (null, or a
            /// nearly full region: the inline behaviour). Call finish().
            pub fn beginIn(out: *Text, layout: *const Shape, region: ?*types.ValueBytes) Error!Writer {
                if (comptime capacity >= @sizeOf(usize)) if (region) |values| if (values.available().len > capacity) {
                    const total = try layout.checkedCount();
                    const space = values.available();
                    const len = try writeHeader(space, layout);
                    out.len = 0;
                    return .{ .out = out, .buf = .{ .bytes = space, .len = len, .wide = true }, .element = layout.element, .expected = total, .region = values, .start = values.used };
                };
                return begin(out, layout);
            }

            /// The bytes written so far.
            pub fn bytes(self: *const Writer) []const u8 {
                return self.buf.bytes[0..self.buf.len];
            }

            /// Claims the bytes written so far before an element is evaluated.
            pub fn hold(self: *Writer) void {
                if (self.region) |values| values.used = self.start + self.buf.len;
            }

            /// After the evaluation: whatever it spilled into the region sits
            /// at the claimed end, so the written bytes move above it.
            pub fn rejoin(self: *Writer) Error!void {
                const values = self.region orelse return;
                const end = self.start + self.buf.len;
                if (values.used <= end) return;
                const to = values.used;
                if (self.buf.len > values.bytes.len - to) return error.WorkspaceCapacity;
                @memcpy(values.bytes[to..][0..self.buf.len], values.bytes[self.start..end]);
                self.start = to;
                self.buf.bytes = values.bytes[to..];
            }

            /// Gives the region bytes back (a failed build).
            pub fn discard(self: *const Writer) void {
                if (self.region) |values| values.used = self.start;
            }

            /// The result into `out`: inline when it fits a cell, else out
            /// of line in the region (ProgramLimitExceeded past `limit`).
            pub fn finish(self: *Writer, limit: usize) Error!void {
                const values = self.region orelse {
                    self.out.len = self.buf.len;
                    return;
                };
                const result = self.buf.bytes[0..self.buf.len];
                values.used = self.start;
                if (result.len > capacity) {
                    if (result.len > limit) return error.ProgramLimitExceeded;
                    values.used = self.start + result.len;
                }
                self.out.* = Text.fromValueBytes(result);
            }

            /// Element bytes copied as they are (`count` elements in this
            /// array's layout; `nulls` when one of them is NULL).
            pub fn appendRaw(self: *Writer, raw: []const u8, count: usize, nulls: bool) Error!void {
                if (count > self.expected - self.written) return error.InvalidChangeRecord;
                self.written += count;
                if (nulls) self.buf.bytes[2] |= 1;
                try put(&self.buf, raw);
                if (self.region == null) self.out.len = self.buf.len;
            }

            pub fn append(self: *Writer, cell: *const Cell) Error!void {
                try self.appendCell(cell);
                if (self.region == null) self.out.len = self.buf.len;
            }

            fn appendCell(self: *Writer, cell: *const Cell) Error!void {
                if (self.written == self.expected) return error.InvalidChangeRecord;
                self.written += 1;
                if (cell.* == .null_value) {
                    self.buf.bytes[2] |= 1;
                    return put(&self.buf, &.{0});
                }
                if (@as(V.CellTag, cell.*) != V.cellTag(self.element)) return error.TypeMismatch;
                if (self.element == .text) {
                    if (role_defaults.symbol(cell.text.slice())) |code| return put(&self.buf, &.{code});
                }
                try put(&self.buf, &.{1});
                try encode(&self.buf, self.element, cell);
            }

            /// Every element of the shape was appended.
            pub fn complete(self: *const Writer) bool {
                return self.written == self.expected;
            }
        };

        /// Element payloads for other in-cell layouts (range bounds).
        pub fn encodeElement(out: *Text, element: DataType, cell: *const Cell) Error!void {
            var sink = Out.of(out);
            defer out.len = sink.len;
            return encode(&sink, element, cell);
        }

        /// encodeElement into any Out (records out of line).
        pub fn encodeElementOut(out: *Out, element: DataType, cell: *const Cell) Error!void {
            return encode(out, element, cell);
        }

        pub fn decodeElement(bytes: []const u8, at: *usize, element: DataType) Cell {
            return decode(bytes, at, element);
        }

        pub fn putBytes(out: *Text, bytes: []const u8) Error!void {
            var sink = Out.of(out);
            defer out.len = sink.len;
            return put(&sink, bytes);
        }

        pub fn putBytesOut(out: *Out, bytes: []const u8) Error!void {
            return put(out, bytes);
        }

        /// The length before a text-like payload: u16, or for 65535 bytes
        /// and more the marker 0xffff and a u32 (one form per length, so
        /// equal values keep equal bytes). Records use it too.
        pub fn putLength(out: *Out, len: usize) Error!void {
            if (len < 0xffff) return putInt(out, u16, @intCast(len));
            if (len > 0xffffffff) return error.ProgramLimitExceeded;
            try putInt(out, u16, 0xffff);
            try putInt(out, u32, @intCast(len));
        }

        pub fn takeLength(bytes: []const u8, at: *usize) usize {
            const len = getInt(u16, bytes, at);
            return if (len == 0xffff) getInt(u32, bytes, at) else len;
        }

        fn putText(out: *Out, bytes: []const u8) Error!void {
            try putLength(out, bytes.len);
            try put(out, bytes);
        }

        fn encode(out: *Out, element: DataType, cell: *const Cell) Error!void {
            switch (cell.*) {
                .null_value => unreachable,
                .integer => |value| switch (element) {
                    .smallint => {
                        if (value < -32768 or value > 32767) return error.NumericValueOutOfRange;
                        try putInt(out, i16, @intCast(value));
                    },
                    .integer32 => {
                        if (value < -2147483648 or value > 2147483647) return error.IntegerOverflow;
                        try putInt(out, i32, @intCast(value));
                    },
                    .oid, .xid => {
                        if (value < 0 or value > 4294967295) return error.NumericValueOutOfRange;
                        try putInt(out, u32, @intCast(value));
                    },
                    else => try putInt(out, i64, value),
                },
                .boolean => |value| try put(out, &.{@intFromBool(value)}),
                .text, .jsonb, .bpchar, .bytea, .range, .xml, .tsvector, .tsquery, .geo, .multirange => |*text| try putText(out, text.slice()),
                .float4 => |value| try putInt(out, u32, @bitCast(value)),
                .float8 => |value| try putInt(out, u64, @bitCast(value)),
                .numeric => |*value| {
                    if (value.long) {
                        // A long element: limb count 0xff, u32 length, limbs.
                        const bytes = value.longBytes();
                        try put(out, &.{ @intFromEnum(value.special), @intFromBool(value.negative), 0xff });
                        try putInt(out, u16, value.dscale);
                        try putInt(out, u32, @intCast(bytes.len));
                        try put(out, bytes);
                        return;
                    }
                    var limbs: usize = value.limbs.len;
                    while (limbs != 0 and value.limbs[limbs - 1] == 0) limbs -= 1;
                    try put(out, &.{ @intFromEnum(value.special), @intFromBool(value.negative), @intCast(limbs) });
                    try putInt(out, u16, value.dscale);
                    for (value.limbs[0..limbs]) |limb| try putInt(out, u64, limb);
                },
                .date => |value| try putInt(out, i32, value),
                .timestamp, .timestamptz, .time, .money => |value| try putInt(out, i64, value),
                .interval => |value| {
                    try putInt(out, i32, value.months);
                    try putInt(out, i32, value.days);
                    try putInt(out, i64, value.us);
                },
                .uuid => |*value| try put(out, value),
                .timetz => |value| {
                    try putInt(out, i64, value.us);
                    try putInt(out, i32, value.zone);
                },
                .bits => |*value| {
                    try putInt(out, u32, @intCast(value.len));
                    try put(out, value.slice());
                },
                .pg_lsn, .xid8, .tid => |value| try putInt(out, u64, value),
                .inet => |*value| {
                    try put(out, &.{ value.family, value.bits, @intFromBool(value.cidr) });
                    try put(out, &value.address);
                },
                .macaddr => |*value| try put(out, value),
                .macaddr8 => |*value| try put(out, value),
                .regtype, .regproc => |value| try putInt(out, u32, value),
                .pg_internal_char => |value| try putInt(out, u8, value),
                .point => |value| {
                    try putInt(out, u64, @bitCast(value.x));
                    try putInt(out, u64, @bitCast(value.y));
                },
                .box => |value| for ([_]f64{ value.high.x, value.high.y, value.low.x, value.low.y }) |coordinate| try putInt(out, u64, @bitCast(coordinate)),
                // A composite element (records lane): its record bytes.
                .record => |*text| try putText(out, text.slice()),
                // Enum elements (domains lane): type and sort key.
                .enum_value => |value| {
                    try putInt(out, u32, value.type_oid);
                    try putInt(out, u64, value.key);
                },
                // An array is no array element (no arrays of arrays); an
                // array-typed range bound (round 15, types lane: a range
                // over int4[]) keeps its array bytes.
                .array => |*text| {
                    if (types.elementData(element) == null) return error.TypeMismatch;
                    try putText(out, text.slice());
                },
            }
        }

        fn takeText(bytes: []const u8, at: *usize) Text {
            const len = takeLength(bytes, at);
            const text = Text.fromValueBytes(bytes[at.*..][0..len]);
            at.* += len;
            return text;
        }

        fn decode(bytes: []const u8, at: *usize, element: DataType) Cell {
            return switch (V.cellTag(element)) {
                .null_value => unreachable,
                .array => .{ .array = takeText(bytes, at) },
                .record => .{ .record = takeText(bytes, at) },
                .integer => .{ .integer = switch (element) {
                    .smallint => getInt(i16, bytes, at),
                    .integer32 => getInt(i32, bytes, at),
                    .oid, .xid => getInt(u32, bytes, at),
                    else => getInt(i64, bytes, at),
                } },
                .boolean => blk: {
                    at.* += 1;
                    break :blk .{ .boolean = bytes[at.* - 1] != 0 };
                },
                .text => .{ .text = takeText(bytes, at) },
                .jsonb => .{ .jsonb = takeText(bytes, at) },
                .bpchar => .{ .bpchar = takeText(bytes, at) },
                .bytea => .{ .bytea = takeText(bytes, at) },
                .range => .{ .range = takeText(bytes, at) },
                .xml => .{ .xml = takeText(bytes, at) },
                .geo => .{ .geo = takeText(bytes, at) },
                .multirange => .{ .multirange = takeText(bytes, at) },
                .regtype => .{ .regtype = getInt(u32, bytes, at) },
                .regproc => .{ .regproc = getInt(u32, bytes, at) },
                .pg_internal_char => .{ .pg_internal_char = getInt(u8, bytes, at) },
                .tsvector => .{ .tsvector = takeText(bytes, at) },
                .tsquery => .{ .tsquery = takeText(bytes, at) },
                .float4 => .{ .float4 = @bitCast(getInt(u32, bytes, at)) },
                .float8 => .{ .float8 = @bitCast(getInt(u64, bytes, at)) },
                .numeric => blk: {
                    var value: numeric.Numeric = .{ .special = @enumFromInt(bytes[at.*]), .negative = bytes[at.* + 1] != 0 };
                    const limbs = bytes[at.* + 2];
                    at.* += 3;
                    value.dscale = getInt(u16, bytes, at);
                    if (limbs == 0xff) {
                        const size = getInt(u32, bytes, at);
                        const long = numeric.fromLong(bytes[at.*..][0..size], value.dscale, value.negative);
                        at.* += size;
                        break :blk .{ .numeric = long };
                    }
                    for (0..limbs) |index| value.limbs[index] = getInt(u64, bytes, at);
                    break :blk .{ .numeric = value };
                },
                .date => .{ .date = getInt(i32, bytes, at) },
                .timestamp => .{ .timestamp = getInt(i64, bytes, at) },
                .timestamptz => .{ .timestamptz = getInt(i64, bytes, at) },
                .time => .{ .time = getInt(i64, bytes, at) },
                .money => .{ .money = getInt(i64, bytes, at) },
                .interval => blk: {
                    const months = getInt(i32, bytes, at);
                    const days = getInt(i32, bytes, at);
                    break :blk .{ .interval = .{ .months = months, .days = days, .us = getInt(i64, bytes, at) } };
                },
                .uuid => blk: {
                    at.* += 16;
                    break :blk .{ .uuid = bytes[at.* - 16 ..][0..16].* };
                },
                .timetz => blk: {
                    const us = getInt(i64, bytes, at);
                    break :blk .{ .timetz = .{ .us = us, .zone = getInt(i32, bytes, at) } };
                },
                .bits => blk: {
                    const len = getInt(u32, bytes, at);
                    var value: V.BitString = .{ .len = len };
                    const count = (len + 7) / 8;
                    @memcpy(value.bytes[0..count], bytes[at.*..][0..count]);
                    at.* += count;
                    break :blk .{ .bits = value };
                },
                .pg_lsn => .{ .pg_lsn = getInt(u64, bytes, at) },
                .xid8 => .{ .xid8 = getInt(u64, bytes, at) },
                .tid => .{ .tid = getInt(u64, bytes, at) },
                .inet => blk: {
                    var value: V.Cell = .{ .inet = .{ .family = bytes[at.*], .bits = bytes[at.* + 1], .cidr = bytes[at.* + 2] != 0 } };
                    @memcpy(&value.inet.address, bytes[at.* + 3 ..][0..16]);
                    at.* += 19;
                    break :blk value;
                },
                .macaddr => blk: {
                    at.* += 6;
                    break :blk .{ .macaddr = bytes[at.* - 6 ..][0..6].* };
                },
                .macaddr8 => blk: {
                    at.* += 8;
                    break :blk .{ .macaddr8 = bytes[at.* - 8 ..][0..8].* };
                },
                .point => blk: {
                    const x: f64 = @bitCast(getInt(u64, bytes, at));
                    break :blk .{ .point = .{ .x = x, .y = @bitCast(getInt(u64, bytes, at)) } };
                },
                .enum_value => blk: {
                    const type_oid = getInt(u32, bytes, at);
                    break :blk .{ .enum_value = .{ .type_oid = type_oid, .key = getInt(u64, bytes, at) } };
                },
                .box => blk: {
                    var coordinates: [4]f64 = undefined;
                    for (&coordinates) |*coordinate| coordinate.* = @bitCast(getInt(u64, bytes, at));
                    break :blk .{ .box = .{ .high = .{ .x = coordinates[0], .y = coordinates[1] }, .low = .{ .x = coordinates[2], .y = coordinates[3] } } };
                },
            };
        }

        /// The elements of a text-like array (text, varchar, name) as slices
        /// into `bytes` in row-major order, NULL elements as null; stores
        /// the first out.len and returns the element count (B11).
        pub fn textSlices(bytes: []const u8, out: []?[]const u8) usize {
            var at = bodyStart(bytes);
            const total = shape(bytes).count();
            for (0..total) |index| {
                const flag = bytes[at];
                at += 1;
                var item: ?[]const u8 = null;
                if (flag == 1) {
                    const len = takeLength(bytes, &at);
                    item = bytes[at..][0..len];
                    at += len;
                } else if (flag != 0) {
                    item = role_defaults.string(flag);
                }
                if (index < out.len) out[index] = item;
            }
            return total;
        }

        /// Sequential element access in row-major order.
        pub const Reader = struct {
            bytes: []const u8,
            element: DataType,
            at: usize,
            index: usize = 0,
            total: usize,

            pub fn init(bytes: []const u8) Reader {
                const layout = shape(bytes);
                return .{ .bytes = bytes, .element = layout.element, .at = bodyStart(bytes), .total = layout.count() };
            }

            /// The next element (NULL as null_value); false after the last.
            pub fn next(self: *Reader, out: *Cell) bool {
                if (self.index == self.total) return false;
                self.index += 1;
                const flag = self.bytes[self.at];
                self.at += 1;
                switch (flag) {
                    0 => out.* = .null_value,
                    1 => out.* = decode(self.bytes, &self.at, self.element),
                    else => {
                        const value = role_defaults.string(flag);
                        out.* = .{ .text = .{ .len = value.len } };
                        @memcpy(out.text.bytes[0..value.len], value);
                    },
                }
                return true;
            }

            /// Skips the next element.
            pub fn skip(self: *Reader) void {
                var ignored: Cell = undefined;
                _ = self.next(&ignored);
            }
        };

        /// array_cmp.
        pub fn compare(a: []const u8, b: []const u8) i8 {
            const left = shape(a);
            const right = shape(b);
            if (left.element != right.element) return if (@intFromEnum(left.element) < @intFromEnum(right.element)) -1 else 1;
            var x = Reader.init(a);
            var y = Reader.init(b);
            var p: Cell = undefined;
            var q: Cell = undefined;
            while (x.index < x.total and y.index < y.total) {
                _ = x.next(&p);
                _ = y.next(&q);
                const p_null = p == .null_value;
                const q_null = q == .null_value;
                if (p_null and q_null) continue;
                if (p_null) return 1;
                if (q_null) return -1;
                const order = V.compare(&p, &q);
                if (order != 0) return order;
            }
            if (x.total != y.total) return if (x.total < y.total) -1 else 1;
            if (left.ndim != right.ndim) return if (left.ndim < right.ndim) -1 else 1;
            for (0..left.ndim) |dim| if (left.dims[dim] != right.dims[dim]) return if (left.dims[dim] < right.dims[dim]) -1 else 1;
            for (0..left.ndim) |dim| if (left.lbounds[dim] != right.lbounds[dim]) return if (left.lbounds[dim] < right.lbounds[dim]) -1 else 1;
            return 0;
        }

        /// A hash word consistent with compare: the element type, the shape
        /// and every element's own hash (NULL elements as a fixed word).
        pub fn hash(bytes: []const u8) u64 {
            const layout = shape(bytes);
            var code: u64 = 0x9e3779b97f4a7c15 ^ @as(u64, @intFromEnum(layout.element));
            code = mixWord(code, layout.ndim);
            for (0..layout.ndim) |dim| {
                code = mixWord(code, layout.dims[dim]);
                code = mixWord(code, @as(u32, @bitCast(layout.lbounds[dim])));
            }
            var reader = Reader.init(bytes);
            var cell: Cell = undefined;
            while (reader.next(&cell)) code = mixWord(code, if (cell == .null_value) 0x6a09e667f3bcc908 else V.hash(&cell));
            return code;
        }

        fn mixWord(code: u64, word: u64) u64 {
            var out = (code ^ word) *% 0xff51afd7ed558ccd;
            out ^= out >> 33;
            return out;
        }
    };
}
