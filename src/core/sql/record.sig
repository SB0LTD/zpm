//! Composite (row) values (Layer 0, B11 wave 5 composite lane), after
//! PostgreSQL's rowtypes.c.
//!
//! A record value lives inline in one cell (Config.text_bytes), or (value-heap
//! lane) out of line in the statement value region and the value heap when
//! it is longer (Builder.beginIn; without value memory TextCapacity, 54000):
//!   [0..4] type OID u32 (the composite type, or 2249 `record` for an
//!   anonymous record), [4] field count u8, then per field: DataType ordinal
//!   u8, typmod i32, flag u8 (0 NULL, 1 present) and, when present, the value
//!   as an array element payload (array.sig), or for an array-typed or
//!   record field a length (Arrays.putLength) and the array's or record's bytes. Integers
//!   are little-endian.
//! An anonymous record (2249) of a FROM item's whole row may end with its
//! column names after the last field (round 4, types lane: PostgreSQL's
//! blessed transient row type): per field a u8 length and the name's bytes.
//! Readers stop at the field count, so only row_to_json / to_json, which
//! label the fields, look past it (Records.names).
//! A record of a named type with versioned attributes ends with its stamp
//! (round 22, docs/SQL_COMPOSITE_VERSIONS.md): the type's version u32 and,
//! after a DROP ATTRIBUTE, its newest drop u32. Bits 1 and 2 of the first
//! field's flag byte say so (bit 0 is "present"); a record without fields
//! has none.
//! A record field (B11 wave 6, records lane) carries its composite type's OID
//! as its typmod (-1: an anonymous record); records nest at most
//! Config.record_depth levels (StatementTooComplex, 54001, beyond), so every
//! walk over a value is bounded. The payload is an in-memory encoding:
//! change records use value tags 57 (flat) and 49 (nested; change_log.sig)
//! and the wire record_out / record_send.
//!
//! Ordering is record_cmp: field by field (two NULLs are equal and NULL sorts
//! after every value), then fewer fields first. Equality (record_eq) is
//! ordering equality, and hashing is consistent with it.
const std = @import("std");
const types = @import("types.sig");
const row_versions = @import("row_versions.sig");
const Error = types.Error;
pub const Stamp = row_versions.Stamp;
const DataType = types.DataType;

pub const header_bytes: usize = 5;
/// Fields of one record value (the count is one byte).
pub const max_fields: usize = 255;

fn readU32(bytes: []const u8, at: usize) u32 {
    var value: u32 = 0;
    for (0..4) |index| value |= @as(u32, bytes[at + index]) << @intCast(index * 8);
    return value;
}

fn writeU32(out: []u8, value: u32) void {
    for (0..4) |index| out[index] = @truncate(value >> @intCast(index * 8));
}

/// The record's type OID (2249 for an anonymous record).
pub fn typeOid(bytes: []const u8) u32 {
    if (bytes.len < header_bytes) return types.record_oid;
    return readU32(bytes, 0);
}

/// The number of fields.
pub fn fieldCount(bytes: []const u8) usize {
    if (bytes.len < header_bytes) return 0;
    return bytes[4];
}

/// The first field's flag byte: present, and what follows the last field.
const flag_at: usize = header_bytes + 5;
const flag_present: u8 = 1;
const flag_version: u8 = 2;
const flag_dropped: u8 = 4;

/// The stamp a value was formed with (all 0: before versions).
pub fn stampOf(bytes: []const u8) Stamp {
    if (bytes.len <= flag_at or bytes[4] == 0) return .{};
    const flags = bytes[flag_at];
    if (flags & flag_version == 0) return .{};
    if (flags & flag_dropped == 0) return .{ .version = readU32(bytes, bytes.len - 4) };
    return .{ .version = readU32(bytes, bytes.len - 8), .dropped = readU32(bytes, bytes.len - 4) };
}

fn stampBytes(stamp: Stamp) usize {
    return if (stamp.dropped != 0) 8 else if (stamp.version != 0) 4 else 0;
}

/// Writes the stamp after a record of `len` bytes at the start of `out`
/// (room checked by the caller); the record's whole length.
fn putStamp(out: []u8, len: usize, stamp: Stamp) usize {
    if (out[4] == 0) return len;
    const flags = &out[flag_at];
    flags.* &= flag_present;
    const size = stampBytes(stamp);
    if (size == 0) return len;
    flags.* |= flag_version;
    writeU32(out[len..][0..4], stamp.version);
    if (size == 8) {
        flags.* |= flag_dropped;
        writeU32(out[len + 4 ..][0..4], stamp.dropped);
    }
    return len + size;
}

/// isspace() in the C locale (record_out quoting, record_in).
pub fn space(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r' or byte == 0x0b or byte == 0x0c;
}

/// record_out's quoting of one field's text: double quotes when the text
/// is empty or holds a quote, backslash, parenthesis, comma or space;
/// quotes and backslashes are doubled inside them.
pub fn appendQuoted(out: []u8, used: *usize, text: []const u8) Error!void {
    var quote = text.len == 0;
    for (text) |byte| {
        if (byte == '"' or byte == '\\' or byte == '(' or byte == ')' or byte == ',' or space(byte)) {
            quote = true;
            break;
        }
    }
    var need: usize = text.len + if (quote) @as(usize, 2) else 0;
    for (text) |byte| {
        if (byte == '"' or byte == '\\') need += 1;
    }
    if (need > out.len - used.*) return error.TextCapacity;
    var at = used.*;
    if (quote) {
        out[at] = '"';
        at += 1;
    }
    for (text) |byte| {
        if (byte == '"' or byte == '\\') {
            out[at] = byte;
            at += 1;
        }
        out[at] = byte;
        at += 1;
    }
    if (quote) {
        out[at] = '"';
        at += 1;
    }
    used.* = at;
}

/// One field of record_in's text (rowtypes.c): null for an empty unquoted
/// field. `at` starts at the field and ends on its ',' or ')'.
pub const FieldText = struct { len: usize, null_value: bool };

pub fn scanField(input: []const u8, at: *usize, out: []u8) Error!FieldText {
    var i = at.*;
    if (i >= input.len) return error.InvalidTextRepresentation;
    if (input[i] == ',' or input[i] == ')') return .{ .len = 0, .null_value = true };
    var len: usize = 0;
    var quoted = false;
    while (true) {
        if (i >= input.len) return error.InvalidTextRepresentation;
        const byte = input[i];
        if (!quoted and (byte == ',' or byte == ')')) break;
        i += 1;
        var keep: ?u8 = null;
        if (byte == '\\') {
            if (i >= input.len) return error.InvalidTextRepresentation;
            keep = input[i];
            i += 1;
        } else if (byte == '"') {
            if (!quoted) {
                quoted = true;
            } else if (i < input.len and input[i] == '"') {
                keep = '"';
                i += 1;
            } else quoted = false;
        } else keep = byte;
        if (keep) |value| {
            if (len == out.len) return error.TextCapacity;
            out[len] = value;
            len += 1;
        }
    }
    at.* = i;
    return .{ .len = len, .null_value = false };
}

pub fn Records(comptime V: type) type {
    return struct {
        const Cell = V.Cell;
        const Text = V.Text;
        const A = V.Arrays;
        pub const capacity: usize = @as(Text, .{}).bytes.len;

        /// The nesting depth of a record value (1: no record field), walked
        /// with an explicit stack: StatementTooComplex beyond record_depth.
        pub fn nesting(bytes: []const u8) Error!usize {
            var stack: [V.record_depth]Reader = undefined;
            stack[0] = Reader.init(bytes);
            var top: usize = 1;
            var deepest: usize = 1;
            var item: Field = .{};
            while (top != 0) {
                const level = &stack[top - 1];
                if (!level.next(&item)) {
                    top -= 1;
                    continue;
                }
                if (item.cell != .record) continue;
                if (top == V.record_depth) return error.StatementTooComplex;
                // The nested bytes inside the outer value (the length, then
                // the record), not the field copy `item` is reused for.
                var start = level.last;
                _ = A.takeLength(level.bytes, &start);
                stack[top] = Reader.init(level.bytes[start..level.at]);
                top += 1;
                deepest = @max(deepest, top);
            }
            return deepest;
        }

        pub const Field = struct { data_type: DataType = .text, typmod: i32 = -1, cell: Cell = .null_value };

        /// The record's type OID (2249 for an anonymous record).
        pub fn typeOf(bytes: []const u8) u32 {
            return typeOid(bytes);
        }

        pub fn count(bytes: []const u8) usize {
            return fieldCount(bytes);
        }

        /// Appends the fields of one record into `out`.
        ///
        /// begin() writes into the cell (TextCapacity beyond it); beginIn()
        /// with a statement value region (value-heap lane) writes into the
        /// region's free space and finish() keeps a record longer than a
        /// cell there out of line (inline otherwise), as Arrays.Writer.
        /// hold() and rejoin() bracket a field evaluated mid-build.
        pub const Builder = struct {
            out: *Text,
            buf: A.Out,
            count: usize = 0,
            region: ?*types.ValueBytes = null,
            start: usize = 0,
            /// The type's stamp now (value.sig recordBuilder), written by
            /// finish.
            stamp: Stamp = .{},

            pub fn begin(out: *Text, type_oid: u32) Error!Builder {
                if (capacity < header_bytes) return error.TextCapacity;
                out.len = header_bytes;
                writeU32(out.bytes[0..4], type_oid);
                out.bytes[4] = 0;
                return .{ .out = out, .buf = A.Out.of(out) };
            }

            /// begin() that may outgrow a cell into `region`. Call finish().
            pub fn beginIn(out: *Text, type_oid: u32, region: ?*types.ValueBytes) Error!Builder {
                if (comptime capacity >= @sizeOf(usize)) if (region) |values| if (values.available().len > capacity) {
                    const free = values.available();
                    writeU32(free[0..4], type_oid);
                    free[4] = 0;
                    out.len = 0;
                    return .{ .out = out, .buf = .{ .bytes = free, .len = header_bytes, .wide = true }, .region = values, .start = values.used };
                };
                return begin(out, type_oid);
            }

            /// Claims the bytes written so far before a field is evaluated.
            pub fn hold(self: *Builder) void {
                if (self.region) |values| values.used = self.start + self.buf.len;
            }

            /// After the evaluation: the written bytes move above whatever
            /// it spilled into the region.
            pub fn rejoin(self: *Builder) Error!void {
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
            pub fn discard(self: *const Builder) void {
                if (self.region) |values| values.used = self.start;
            }

            /// The record into `out`: inline when it fits a cell, else out
            /// of line in the region (ProgramLimitExceeded past `limit`).
            pub fn finish(self: *Builder, limit: usize) Error!void {
                if (self.count != 0 and stampBytes(self.stamp) != 0) {
                    const len = self.buf.len;
                    try A.putBytesOut(&self.buf, (&[_]u8{0} ** 8)[0..stampBytes(self.stamp)]);
                    _ = putStamp(self.buf.bytes[0..self.buf.len], len, self.stamp);
                }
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

            pub fn append(self: *Builder, data_type: DataType, typmod: i32, cell: *const Cell) Error!void {
                try self.appendField(data_type, typmod, cell);
                if (self.region == null) self.out.len = self.buf.len;
            }

            /// After every field: the next field's column name (the
            /// names trailer of an anonymous whole-row record).
            pub fn appendName(self: *Builder, name: []const u8) Error!void {
                const len: usize = @min(name.len, 255);
                try A.putBytesOut(&self.buf, &.{@as(u8, @intCast(len))});
                try A.putBytesOut(&self.buf, name[0..len]);
                if (self.region == null) self.out.len = self.buf.len;
            }

            fn appendField(self: *Builder, data_type: DataType, typmod: i32, cell: *const Cell) Error!void {
                if (self.count == max_fields) return error.ColumnCapacity;
                // A record field nests (records lane): bounded depth.
                if (data_type == .record and cell.* == .record and try nesting(cell.record.slice()) >= V.record_depth) return error.StatementTooComplex;
                var head: [6]u8 = undefined;
                head[0] = @intFromEnum(data_type);
                writeU32(head[1..5], @bitCast(typmod));
                head[5] = @intFromBool(cell.* != .null_value);
                try A.putBytesOut(&self.buf, &head);
                if (cell.* != .null_value) {
                    if (@as(V.CellTag, cell.*) != V.cellTag(data_type)) return error.TypeMismatch;
                    if (cell.* == .array or cell.* == .record) {
                        const bytes = if (cell.* == .array) cell.array.slice() else cell.record.slice();
                        try A.putLength(&self.buf, bytes.len);
                        try A.putBytesOut(&self.buf, bytes);
                    } else try A.encodeElementOut(&self.buf, data_type, cell);
                }
                self.count += 1;
                self.buf.bytes[4] = @intCast(self.count);
            }
        };

        /// Builds a record whose record fields are written in place (B11
        /// wave 6, records lane: change-record replay): `open` starts a
        /// record field, `close` ends it and backpatches its length, so one
        /// output holds every level (at most record_depth).
        pub const NestedBuilder = struct {
            out: *Text,
            buf: A.Out,
            levels: [V.record_depth]Level = undefined,
            top: usize = 0,
            region: ?*types.ValueBytes = null,
            start: usize = 0,

            const Level = struct { count_at: usize, count: usize, start: usize, stamp: Stamp = .{} };

            /// The stamp of the innermost open record.
            pub fn setStamp(self: *NestedBuilder, stamp: Stamp) void {
                self.levels[self.top - 1].stamp = stamp;
            }

            fn putLevelStamp(self: *NestedBuilder, level: *const Level) Error!void {
                const size = stampBytes(level.stamp);
                if (size == 0 or level.count == 0) return;
                const len = self.buf.len - level.start;
                try A.putBytesOut(&self.buf, (&[_]u8{0} ** 8)[0..size]);
                _ = putStamp(self.buf.bytes[level.start..self.buf.len], len, level.stamp);
            }

            pub fn begin(out: *Text, type_oid: u32) Error!NestedBuilder {
                if (capacity < header_bytes) return error.TextCapacity;
                out.len = header_bytes;
                writeU32(out.bytes[0..4], type_oid);
                out.bytes[4] = 0;
                var self: NestedBuilder = .{ .out = out, .buf = A.Out.of(out) };
                self.levels[0] = .{ .count_at = 4, .count = 0, .start = 0 };
                self.top = 1;
                return self;
            }

            /// begin() that may outgrow a cell into `region` (value-heap
            /// lane), as Builder.beginIn. Call finish().
            pub fn beginIn(out: *Text, type_oid: u32, region: ?*types.ValueBytes) Error!NestedBuilder {
                if (comptime capacity >= @sizeOf(usize)) if (region) |values| if (values.available().len > capacity) {
                    const free = values.available();
                    writeU32(free[0..4], type_oid);
                    free[4] = 0;
                    out.len = 0;
                    var self: NestedBuilder = .{ .out = out, .buf = .{ .bytes = free, .len = header_bytes, .wide = true }, .region = values, .start = values.used };
                    self.levels[0] = .{ .count_at = 4, .count = 0, .start = 0 };
                    self.top = 1;
                    return self;
                };
                return begin(out, type_oid);
            }

            /// Claims the bytes written so far before a field is decoded.
            pub fn hold(self: *NestedBuilder) void {
                if (self.region) |values| values.used = self.start + self.buf.len;
            }

            /// The written bytes move above whatever the decoding spilled.
            pub fn rejoin(self: *NestedBuilder) Error!void {
                const values = self.region orelse return;
                const end = self.start + self.buf.len;
                if (values.used <= end) return;
                const to = values.used;
                if (self.buf.len > values.bytes.len - to) return error.WorkspaceCapacity;
                @memcpy(values.bytes[to..][0..self.buf.len], values.bytes[self.start..end]);
                self.start = to;
                self.buf.bytes = values.bytes[to..];
            }

            pub fn discard(self: *const NestedBuilder) void {
                if (self.region) |values| values.used = self.start;
            }

            /// The record into `out`: inline when it fits a cell, else out
            /// of line in the region (ProgramLimitExceeded past `limit`).
            pub fn finish(self: *NestedBuilder, limit: usize) Error!void {
                try self.putLevelStamp(&self.levels[0]);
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

            fn sync(self: *NestedBuilder) void {
                if (self.region == null) self.out.len = self.buf.len;
            }

            fn head(self: *NestedBuilder, data_type: DataType, typmod: i32, present: bool) Error!void {
                const level = &self.levels[self.top - 1];
                if (level.count == max_fields) return error.ColumnCapacity;
                var bytes: [6]u8 = undefined;
                bytes[0] = @intFromEnum(data_type);
                writeU32(bytes[1..5], @bitCast(typmod));
                bytes[5] = @intFromBool(present);
                try A.putBytesOut(&self.buf, &bytes);
                level.count += 1;
                self.buf.bytes[level.count_at] = @intCast(level.count);
            }

            /// A field that is not an open record: NULL, a scalar, an array
            /// or a complete record value.
            pub fn append(self: *NestedBuilder, data_type: DataType, typmod: i32, cell: *const Cell) Error!void {
                defer self.sync();
                if (cell.* != .null_value and @as(V.CellTag, cell.*) != V.cellTag(data_type)) return error.TypeMismatch;
                if (cell.* == .record and try nesting(cell.record.slice()) + self.top > V.record_depth) return error.StatementTooComplex;
                try self.head(data_type, typmod, cell.* != .null_value);
                if (cell.* == .null_value) return;
                if (cell.* == .array or cell.* == .record) {
                    const bytes = if (cell.* == .array) cell.array.slice() else cell.record.slice();
                    try A.putLength(&self.buf, bytes.len);
                    try A.putBytesOut(&self.buf, bytes);
                } else try A.encodeElementOut(&self.buf, data_type, cell);
            }

            /// Starts a record field of composite `typmod` holding a record
            /// of `type_oid`.
            pub fn open(self: *NestedBuilder, typmod: i32, type_oid: u32) Error!void {
                defer self.sync();
                if (self.top == V.record_depth) return error.StatementTooComplex;
                try self.head(.record, typmod, true);
                try A.putBytesOut(&self.buf, &.{ 0, 0 });
                const start = self.buf.len;
                var header: [header_bytes]u8 = undefined;
                writeU32(header[0..4], type_oid);
                header[4] = 0;
                try A.putBytesOut(&self.buf, &header);
                self.levels[self.top] = .{ .count_at = start + 4, .count = 0, .start = start };
                self.top += 1;
            }

            /// Ends the innermost open record field.
            pub fn close(self: *NestedBuilder) Error!void {
                if (self.top < 2) return error.TypeMismatch;
                const level = self.levels[self.top - 1];
                defer self.sync();
                try self.putLevelStamp(&level);
                const len = self.buf.len - level.start;
                self.top -= 1;
                if (len >= 0xffff) {
                    // The long form of the length: the record moves up.
                    if (len > 0xffffffff) return error.ProgramLimitExceeded;
                    try A.putBytesOut(&self.buf, &.{ 0, 0, 0, 0 });
                    std.mem.copyBackwards(u8, self.buf.bytes[level.start + 4 ..][0..len], self.buf.bytes[level.start..][0..len]);
                    writeU32(self.buf.bytes[level.start..][0..4], @intCast(len));
                }
                const short: usize = @min(len, 0xffff);
                self.buf.bytes[level.start - 2] = @truncate(short);
                self.buf.bytes[level.start - 1] = @truncate(short >> 8);
            }
        };

        /// Reads the fields in order.
        pub const Reader = struct {
            bytes: []const u8,
            at: usize = header_bytes,
            index: usize = 0,
            total: usize = 0,
            /// Where the field `next` returned last starts its payload.
            last: usize = header_bytes,

            pub fn init(bytes: []const u8) Reader {
                return .{ .bytes = bytes, .total = fieldCount(bytes) };
            }

            pub fn next(self: *Reader, out: *Field) bool {
                if (self.index >= self.total) return false;
                const raw = self.bytes;
                out.data_type = @enumFromInt(raw[self.at]);
                out.typmod = @bitCast(readU32(raw, self.at + 1));
                const present = raw[self.at + 5] & flag_present != 0;
                self.at += 6;
                self.last = self.at;
                self.index += 1;
                if (!present) {
                    out.cell = .null_value;
                } else if (V.cellTag(out.data_type) == .array) {
                    const len = A.takeLength(raw, &self.at);
                    out.cell = .{ .array = Text.fromValueBytes(raw[self.at..][0..len]) };
                    self.at += len;
                } else if (out.data_type == .record) {
                    // A nested record (records lane).
                    const len = A.takeLength(raw, &self.at);
                    out.cell = .{ .record = Text.fromValueBytes(raw[self.at..][0..len]) };
                    self.at += len;
                } else out.cell = A.decodeElement(raw, &self.at, out.data_type);
                return true;
            }
        };

        /// The column names an anonymous whole-row record carries after
        /// its fields, in field order (empty without them).
        pub const Names = struct {
            bytes: []const u8 = &.{},
            at: usize = 0,

            pub fn next(self: *Names) ?[]const u8 {
                if (self.at >= self.bytes.len) return null;
                const len: usize = self.bytes[self.at];
                if (len > self.bytes.len - self.at - 1) return null;
                const name = self.bytes[self.at + 1 ..][0..len];
                self.at += 1 + len;
                return name;
            }
        };

        pub fn names(bytes: []const u8) Names {
            if (typeOid(bytes) != types.record_oid) return .{};
            var reader = Reader.init(bytes);
            var item: Field = .{};
            while (reader.next(&item)) {}
            return .{ .bytes = bytes[@min(reader.at, bytes.len)..] };
        }

        /// Field `index` (0-based), or null past the last one.
        pub fn field(bytes: []const u8, index: usize) ?Field {
            var reader = Reader.init(bytes);
            var out: Field = .{};
            while (reader.next(&out)) {
                if (reader.index == index + 1) return out;
            }
            return null;
        }

        /// The record with field `index` replaced by `cell` (of the field's
        /// data type), into `out`.
        pub fn withField(bytes: []const u8, index: usize, cell: *const Cell, builder: *Builder) Error!void {
            var reader = Reader.init(bytes);
            var item: Field = .{};
            while (reader.next(&item)) {
                try builder.append(item.data_type, item.typmod, if (reader.index == index + 1) cell else &item.cell);
            }
        }

        /// The same fields under another composite type OID, formed now
        /// (`stamp`). A record longer than a cell is written into `region`:
        /// the bytes it lies in may be a row's.
        pub fn retyped(bytes: []const u8, type_oid: u32, stamp: Stamp, region: ?*types.ValueBytes) Error!Text {
            const len = bytes.len - stampBytes(stampOf(bytes));
            const size = len + if (fieldCount(bytes) != 0) stampBytes(stamp) else 0;
            if (size > capacity) {
                const values = region orelse return error.TextCapacity;
                const out = values.available();
                if (size > out.len) return error.WorkspaceCapacity;
                std.mem.copyForwards(u8, out[0..len], bytes[0..len]);
                writeU32(out[0..4], type_oid);
                _ = putStamp(out[0..size], len, stamp);
                values.used += size;
                return Text.fromValueBytes(out[0..size]);
            }
            var out: Text = .{};
            @memcpy(out.bytes[0..len], bytes[0..len]);
            out.len = len;
            if (len < header_bytes) return out;
            writeU32(out.bytes[0..4], type_oid);
            out.len = putStamp(&out.bytes, len, stamp);
            return out;
        }

        /// A readable older value (row_versions .older) with today's
        /// attributes: dropped ones out, new ones NULL. `layout` yields the
        /// type's live attributes (catalog_objects.CompositeFields).
        pub fn rebuild(bytes: []const u8, history: []const u8, layout: anytype, builder: *Builder) Error!void {
            var mapping = row_versions.Mapping.init(history, stampOf(bytes), fieldCount(bytes));
            var reader = Reader.init(bytes);
            var item: Field = .{};
            var fields = layout;
            const nothing: Cell = .null_value;
            while (fields.next()) |entry| {
                const step = mapping.next();
                for (0..step.skip) |_| _ = reader.next(&item);
                if (step.present and reader.next(&item)) {
                    try builder.append(item.data_type, item.typmod, &item.cell);
                    continue;
                }
                const typed = types.oidType(entry.oid, entry.typmod) orelse return error.UnsupportedStatement;
                try builder.append(types.dataTypeOf(typed.ty), typed.typmod, &nothing);
            }
        }

        pub fn compare(a: []const u8, b: []const u8) i8 {
            var x = Reader.init(a);
            var y = Reader.init(b);
            var p: Field = .{};
            var q: Field = .{};
            while (x.index < x.total and y.index < y.total) {
                _ = x.next(&p);
                _ = y.next(&q);
                const p_null = p.cell == .null_value;
                const q_null = q.cell == .null_value;
                if (p_null and q_null) continue;
                if (p_null) return 1;
                if (q_null) return -1;
                const order = V.compare(&p.cell, &q.cell);
                if (order != 0) return order;
            }
            if (x.total != y.total) {
                if (!sameNamedType(a, b)) return if (x.total < y.total) -1 else 1;
                // Fields the type gained after a value was stored read as
                // NULL there (NULLs sort after every value).
                const longer = if (x.total > y.total) &x else &y;
                while (longer.next(&p)) {
                    if (p.cell != .null_value) return if (x.total > y.total) -1 else 1;
                }
            }
            return 0;
        }

        /// Two values of the same composite type, one stored before the type
        /// gained trailing fields (ADD COLUMN on a table's row type): the
        /// shorter one's missing fields are NULL.
        fn sameNamedType(a: []const u8, b: []const u8) bool {
            const oid = typeOid(a);
            return oid != types.record_oid and oid == typeOid(b);
        }

        /// record_cmp / record_eq look a column's comparison function
        /// (equality operator) up when the column is reached, before its
        /// NULL test, and stop at the first column that decides: the type
        /// of the first reached column without one (no btree opclass; for
        /// equality, no btree or hash opclass), else null.
        pub fn missingOperator(a: []const u8, b: []const u8, equality: bool) ?DataType {
            var x = Reader.init(a);
            var y = Reader.init(b);
            var p: Field = .{};
            var q: Field = .{};
            while (x.index < x.total and y.index < y.total) {
                _ = x.next(&p);
                _ = y.next(&q);
                switch (p.data_type) {
                    .point, .box, .lseg, .line, .path, .polygon, .circle, .json, .xml => return p.data_type,
                    .xid => if (!equality) return p.data_type,
                    else => {},
                }
                const p_null = p.cell == .null_value;
                const q_null = q.cell == .null_value;
                if (p_null and q_null) continue;
                if (p_null or q_null) return null;
                if (V.compare(&p.cell, &q.cell) != 0) return null;
            }
            return null;
        }

        // ---- record_image_cmp (B11 wave 6, records lane) --------------------


        /// record_image_eq / record_image_ne: the same field count and
        /// field types (42804 otherwise), the same NULLs, and every other
        /// field with the same stored bytes (PostgreSQL compares the values'
        /// binary images: 1.0 and 1.00, or -0 and 0, differ).
        pub fn imageEqual(a: []const u8, b: []const u8) Error!bool {
            var x = Reader.init(a);
            var y = Reader.init(b);
            if (x.total != y.total) return error.TypeMismatch;
            var p: Field = .{};
            var q: Field = .{};
            var same = true;
            while (x.next(&p)) {
                _ = y.next(&q);
                const start_x = x.last;
                const start_y = y.last;
                if (p.data_type != q.data_type) return error.TypeMismatch;
                if ((p.cell == .null_value) != (q.cell == .null_value)) {
                    same = false;
                    continue;
                }
                if (p.cell == .null_value) continue;
                if (!std.mem.eql(u8, a[start_x..x.at], b[start_y..y.at])) same = false;
            }
            return same;
        }

        /// record_eq / record_cmp's column checks (rowtypes.c): the same
        /// field count and field types, else 42804.
        pub fn comparable(a: []const u8, b: []const u8) Error!void {
            if (fieldCount(a) != fieldCount(b) and !sameNamedType(a, b)) return error.TypeMismatch;
            var x = Reader.init(a);
            var y = Reader.init(b);
            var p: Field = .{};
            var q: Field = .{};
            while (x.next(&p)) {
                if (!y.next(&q)) break;
                if (p.data_type != q.data_type) return error.TypeMismatch;
            }
        }

        /// record_image_cmp: field by field over binary images (NULLs after
        /// every value, two NULLs equal), as PostgreSQL lays them out:
        /// by-value types compare as unsigned Datums (sign-extended
        /// integers), fixed-length ones bytewise in memory order, varlena
        /// ones bytewise then shorter first. Ordering a field whose image
        /// this engine does not model (jsonb, arrays, ranges, records, ...)
        /// is 0A000.
        pub fn imageCompare(a: []const u8, b: []const u8) Error!i8 {
            var x = Reader.init(a);
            var y = Reader.init(b);
            if (x.total != y.total) return error.TypeMismatch;
            var p: Field = .{};
            var q: Field = .{};
            while (x.next(&p)) {
                _ = y.next(&q);
                if (p.data_type != q.data_type) return error.TypeMismatch;
                const p_null = p.cell == .null_value;
                const q_null = q.cell == .null_value;
                if (p_null and q_null) continue;
                if (p_null) return 1;
                if (q_null) return -1;
                const order = try imageOrder(&p, &q);
                if (order != 0) return order;
            }
            return 0;
        }

        /// The order of a btree record_image_ops key: values are equal
        /// exactly when record_image_eq says so. Fields order by their
        /// stored bytes, a total order over every field type; nothing reads
        /// such an index in order, so it need not be record_image_cmp's.
        /// Trailing fields are treated as compare treats them.
        pub fn imageKeyOrder(a: []const u8, b: []const u8) i8 {
            var x = Reader.init(a);
            var y = Reader.init(b);
            var p: Field = .{};
            var q: Field = .{};
            while (x.index < x.total and y.index < y.total) {
                _ = x.next(&p);
                const from_x = x.last;
                _ = y.next(&q);
                const from_y = y.last;
                const p_null = p.cell == .null_value;
                const q_null = q.cell == .null_value;
                if (p_null and q_null) continue;
                if (p_null) return 1;
                if (q_null) return -1;
                if (p.data_type != q.data_type) return order64(@intFromEnum(p.data_type), @intFromEnum(q.data_type));
                const order = orderBytes(a[from_x..x.at], b[from_y..y.at]);
                if (order != 0) return order;
            }
            const longer = if (x.total > y.total) &x else &y;
            while (longer.next(&p)) {
                if (p.cell != .null_value) return if (x.total > y.total) -1 else 1;
            }
            return 0;
        }

        fn order64(a: u64, b: u64) i8 {
            return if (a < b) -1 else if (a > b) 1 else 0;
        }

        fn orderBytes(a: []const u8, b: []const u8) i8 {
            const common = @min(a.len, b.len);
            switch (std.mem.order(u8, a[0..common], b[0..common])) {
                .lt => return -1,
                .gt => return 1,
                .eq => return order64(a.len, b.len),
            }
        }

        /// A by-value Datum: a signed value sign-extended to 64 bits.
        fn datum(value: i64) u64 {
            return @bitCast(value);
        }

        fn putLe(out: []u8, at: *usize, value: u64, bytes: usize) void {
            for (0..bytes) |index| out[at.* + index] = @truncate(value >> @intCast(index * 8));
            at.* += bytes;
        }

        /// The binary image of a non-NULL field whose layout is fixed or
        /// varlena (null for by-value types and unmodeled ones).
        fn image(item: *const Field, out: *[96]u8) ?[]const u8 {
            var at: usize = 0;
            switch (item.cell) {
                .interval => |value| {
                    putLe(out, &at, @bitCast(value.us), 8);
                    putLe(out, &at, @as(u32, @bitCast(value.days)), 4);
                    putLe(out, &at, @as(u32, @bitCast(value.months)), 4);
                },
                .timetz => |value| {
                    putLe(out, &at, @bitCast(value.us), 8);
                    putLe(out, &at, @as(u32, @bitCast(value.zone)), 4);
                },
                .uuid => |value| {
                    @memcpy(out[0..16], &value);
                    at = 16;
                },
                .macaddr => |value| {
                    @memcpy(out[0..6], &value);
                    at = 6;
                },
                .macaddr8 => |value| {
                    @memcpy(out[0..8], &value);
                    at = 8;
                },
                .point => |value| {
                    putLe(out, &at, @bitCast(value.x), 8);
                    putLe(out, &at, @bitCast(value.y), 8);
                },
                .box => |value| for ([_]f64{ value.high.x, value.high.y, value.low.x, value.low.y }) |coordinate| putLe(out, &at, @bitCast(coordinate), 8),
                .inet => |value| {
                    // inet_struct: family (PGSQL_AF_INET 2 / INET6 3),
                    // bits, the address bytes.
                    out[0] = if (value.family == 6) 3 else 2;
                    out[1] = value.bits;
                    const size: usize = if (value.family == 6) 16 else 4;
                    @memcpy(out[2..][0..size], value.address[0..size]);
                    at = 2 + size;
                },
                .numeric => |*value| return if (value.long) null else numericImage(value, out),
                else => return null,
            }
            return out[0..at];
        }

        /// PostgreSQL's numeric varlena data: a short or long header and
        /// base-10000 digits (int16, little-endian), leading and trailing
        /// zero digits stripped; special values are a header alone.
        fn numericImage(value: anytype, out: *[96]u8) []const u8 {
            var at: usize = 0;
            switch (value.special) {
                .nan => {
                    putLe(out, &at, 0xC000, 2);
                    return out[0..at];
                },
                .pinf => {
                    putLe(out, &at, 0xD000, 2);
                    return out[0..at];
                },
                .ninf => {
                    putLe(out, &at, 0xF000, 2);
                    return out[0..at];
                },
                .finite => {},
            }
            // Decimal digits of the coefficient, most significant first.
            var decimal: [80]u8 = undefined;
            var length: usize = 0;
            var rest: u256 = value.coef();
            while (rest != 0) : (length += 1) {
                decimal[decimal.len - 1 - length] = @intCast(rest % 10);
                rest /= 10;
            }
            const digits = decimal[decimal.len - length ..];
            const scale: usize = value.dscale;
            // Integer digit count (may be <= 0) and the digit groups around
            // the decimal point.
            const integer: i64 = @as(i64, @intCast(length)) - @as(i64, @intCast(scale));
            const integer_groups: i64 = if (integer > 0) @divFloor(integer + 3, 4) else 0;
            const fraction_groups: i64 = @intCast((scale + 3) / 4);
            var groups: [40]u16 = undefined;
            const total: usize = @intCast(integer_groups + fraction_groups);
            for (0..total) |group| {
                var word: u16 = 0;
                for (0..4) |position| {
                    // Decimal place of this digit relative to the point:
                    // place 0 is the first fraction digit.
                    const place: i64 = (@as(i64, @intCast(group)) - integer_groups) * 4 + @as(i64, @intCast(position));
                    const index: i64 = integer + place;
                    const digit: u16 = if (index >= 0 and index < @as(i64, @intCast(length))) digits[@intCast(index)] else 0;
                    word = word * 10 + digit;
                }
                groups[group] = word;
            }
            var first: usize = 0;
            var last: usize = total;
            while (first < last and groups[first] == 0) first += 1;
            while (last > first and groups[last - 1] == 0) last -= 1;
            const weight: i64 = if (first == last) 0 else integer_groups - 1 - @as(i64, @intCast(first));
            const negative = value.negative and first != last;
            if (scale <= 0x3F and weight >= -64 and weight <= 63) {
                var header: u16 = 0x8000 | (@as(u16, @intCast(scale)) << 7);
                if (negative) header |= 0x2000;
                if (weight < 0) header |= 0x0040;
                header |= @as(u16, @intCast(weight & 0x3F));
                putLe(out, &at, header, 2);
            } else {
                putLe(out, &at, (if (negative) @as(u16, 0x4000) else 0) | @as(u16, @intCast(scale & 0x3FFF)), 2);
                putLe(out, &at, @as(u16, @bitCast(@as(i16, @intCast(weight)))), 2);
            }
            for (groups[first..last]) |group| putLe(out, &at, group, 2);
            return out[0..at];
        }

        fn imageOrder(p: *const Field, q: *const Field) Error!i8 {
            switch (p.cell) {
                .integer => |value| {
                    const unsigned = p.data_type == .oid or p.data_type == .xid;
                    const left: u64 = if (unsigned) @intCast(value) else datum(value);
                    const right: u64 = if (unsigned) @intCast(q.cell.integer) else datum(q.cell.integer);
                    return order64(left, right);
                },
                .boolean => |value| return order64(@intFromBool(value), @intFromBool(q.cell.boolean)),
                .float4 => |value| return order64(datum(@as(i32, @bitCast(value))), datum(@as(i32, @bitCast(q.cell.float4)))),
                .float8 => |value| return order64(@bitCast(value), @bitCast(q.cell.float8)),
                .date => |value| return order64(datum(value), datum(q.cell.date)),
                .timestamp => |value| return order64(datum(value), datum(q.cell.timestamp)),
                .timestamptz => |value| return order64(datum(value), datum(q.cell.timestamptz)),
                .time => |value| return order64(datum(value), datum(q.cell.time)),
                .money => |value| return order64(datum(value), datum(q.cell.money)),
                .pg_lsn => |value| return order64(value, q.cell.pg_lsn),
                .xid8 => |value| return order64(value, q.cell.xid8),
                .tid => |value| return order64(value, q.cell.tid),
                .regtype => |value| return order64(value, q.cell.regtype),
                .regproc => |value| return order64(value, q.cell.regproc),
                .pg_internal_char => |value| return order64(datum(@as(i8, @bitCast(value))), datum(@as(i8, @bitCast(q.cell.pg_internal_char)))),
                .text => |*value| return orderBytes(value.slice(), q.cell.text.slice()),
                .bpchar => |*value| return orderBytes(value.slice(), q.cell.bpchar.slice()),
                .bytea => |*value| return orderBytes(value.slice(), q.cell.bytea.slice()),
                .xml => |*value| return orderBytes(value.slice(), q.cell.xml.slice()),
                .bits => |*value| {
                    // varbit: bit length int32, then the packed bytes.
                    var left: [8]u8 = undefined;
                    var right: [8]u8 = undefined;
                    var at: usize = 0;
                    putLe(&left, &at, value.len, 4);
                    at = 0;
                    putLe(&right, &at, q.cell.bits.len, 4);
                    const order = orderBytes(left[0..4], right[0..4]);
                    if (order != 0) return order;
                    return orderBytes(value.slice(), q.cell.bits.slice());
                },
                else => {},
            }
            var left_buffer: [96]u8 = undefined;
            var right_buffer: [96]u8 = undefined;
            const left = image(p, &left_buffer) orelse return error.UnsupportedStatement;
            const right = image(q, &right_buffer) orelse return error.UnsupportedStatement;
            return orderBytes(left, right);
        }

        /// Consistent with compare: the type OID does not take part, and
        /// trailing NULL fields do not either (a value stored before its
        /// type gained fields equals one with those fields NULL).
        pub fn hash(bytes: []const u8) u64 {
            var code: u64 = 0x243f6a8885a308d3;
            var reader = Reader.init(bytes);
            var item: Field = .{};
            var nulls: usize = 0;
            while (reader.next(&item)) {
                if (item.cell == .null_value) {
                    nulls += 1;
                    continue;
                }
                while (nulls > 0) : (nulls -= 1) code = mixHash(code, 0x6a09e667f3bcc908);
                code = mixHash(code, V.hash(&item.cell));
            }
            return code;
        }

        fn mixHash(code: u64, word: u64) u64 {
            var next = (code ^ word) *% 0xff51afd7ed558ccd;
            next ^= next >> 29;
            return next;
        }


        /// Whether every field is NULL (`IS NULL`) or none is (`IS NOT
        /// NULL`), as PostgreSQL's row null tests.
        pub fn nullTest(bytes: []const u8, want_null: bool) bool {
            var reader = Reader.init(bytes);
            var item: Field = .{};
            while (reader.next(&item)) {
                if ((item.cell == .null_value) != want_null) return false;
            }
            return true;
        }
    };
}
