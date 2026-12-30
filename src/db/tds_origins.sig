//! Where the columns of a TDS result set come from: the identity, computed,
//! updateable and key flags of COLMETADATA, and the TABNAME, COLINFO and
//! ORDER tokens.
//!
//! The engine finds origins by binding the statement a second time
//! (Connection.columnOrigins), so the session asks only for answers that
//! need them: browse mode (FOR BROWSE, SET NO_BROWSETABLE ON), a server
//! cursor's columns and descriptions without a run (SET FMTONLY ON,
//! sp_prepare, sp_describe_first_result_set). Other result sets say
//! "updatability unknown" and send none of the tokens, which are optional.
//! Source: Microsoft [MS-TDS], sections 2.2.7.4, 2.2.7.5, 2.2.7.17, 2.2.7.22.
const wire = @import("tds_wire.sig");
const Error = wire.Error;
const Writer = wire.Writer;

/// COLMETADATA's Flags beside fNullable.
pub const Flag = struct {
    pub const read_write: u16 = 0x0004;
    /// usUpdateable 2: SQL Server's own value for a plain SELECT.
    pub const unknown: u16 = 0x0008;
    pub const identity: u16 = 0x0010;
    pub const computed: u16 = 0x0020;
    pub const key: u16 = 0x4000;
};

/// COLINFO's Status.
const Status = struct {
    const expression = 0x04;
    const key = 0x08;
    const hidden = 0x10;
    const different_name = 0x20;
};

const max_tables = 64;
const max_order = 32;
const name_bytes = 32768;

/// The origins of one result set with at most `limit` columns. It is too
/// large for a session of its own: it lives in the session's scratch from
/// the question to the metadata.
pub fn Origins(comptime limit: usize) type {
    return struct {
        const Self = @This();
        const Column = struct {
            /// 1-based place in `tables`; 0: an expression.
            table: u8,
            flags: u16,
            name_start: u16,
            name_len: u16,
        };
        const Table = struct {
            namespace: u32,
            alias_start: u16,
            alias_len: u16,
            name_start: u16,
            name_len: u16,
            /// Key columns among the output columns, by place in the key.
            seen: u64 = 0,
            key_count: u16,
        };

        columns: [limit]Column,
        count: usize,
        tables: [max_tables]Table,
        table_count: usize,
        /// Output columns of the leading ORDER BY keys (1-based).
        order: [max_order]u16,
        descending: [max_order]bool,
        order_count: usize,
        /// Every key of the ORDER BY is in `order`.
        order_whole: bool,
        /// Something did not fit: no origins at all.
        full: bool,
        names: [name_bytes]u8,
        used: usize,

        pub fn clear(self: *Self) void {
            self.count = 0;
            self.table_count = 0;
            self.order_count = 0;
            self.order_whole = true;
            self.full = false;
            self.used = 0;
        }

        /// Whether the engine named the origin of all `columns`.
        pub fn known(self: *const Self, columns: usize) bool {
            return !self.full and columns != 0 and self.count == columns;
        }

        fn keep(self: *Self, bytes: []const u8) ?u16 {
            if (bytes.len > self.names.len - self.used) {
                self.full = true;
                return null;
            }
            const start = self.used;
            @memcpy(self.names[start..][0..bytes.len], bytes);
            self.used += bytes.len;
            return @intCast(start);
        }

        fn text(self: *const Self, start: u16, length: u16) []const u8 {
            return self.names[start..][0..length];
        }

        /// Connection.columnOrigins calls this for every output column in
        /// order.
        pub fn take(self: *Self, index: usize, origin: anytype) void {
            if (index != self.count or index >= limit) {
                self.full = true;
                return;
            }
            self.count += 1;
            const column = &self.columns[index];
            column.* = .{ .table = 0, .flags = 0, .name_start = 0, .name_len = 0 };
            const from = origin orelse return;
            const table = self.tableOf(&from) orelse return;
            const name = from.column.name.slice();
            column.name_start = self.keep(name) orelse return;
            column.name_len = @intCast(name.len);
            column.table = @intCast(table + 1);
            column.flags = switch (from.column.default_kind) {
                // SQL Server lets no UPDATE change an identity column.
                .identity_always, .identity_by_default, .mysql_auto_increment => Flag.identity,
                .generated => Flag.computed,
                else => Flag.read_write,
            };
            if (from.key_ordinal != 0 and from.key_ordinal <= 64) {
                column.flags |= Flag.key;
                self.tables[table].seen |= @as(u64, 1) << @intCast(from.key_ordinal - 1);
            }
        }

        /// The table's place in `tables`. The same table under two names is
        /// two entries, as SQL Server lists it.
        fn tableOf(self: *Self, from: anytype) ?usize {
            const alias = from.alias.slice();
            const name = from.table.slice();
            for (self.tables[0..self.table_count], 0..) |*table, index| {
                if (table.namespace == from.namespace and same(self.text(table.name_start, table.name_len), name) and same(self.text(table.alias_start, table.alias_len), alias)) return index;
            }
            if (self.table_count == self.tables.len) {
                self.full = true;
                return null;
            }
            const alias_start = self.keep(alias) orelse return null;
            const name_start = self.keep(name) orelse return null;
            self.tables[self.table_count] = .{
                .namespace = from.namespace,
                .alias_start = alias_start,
                .alias_len = @intCast(alias.len),
                .name_start = name_start,
                .name_len = @intCast(name.len),
                .key_count = from.key_count,
            };
            self.table_count += 1;
            return self.table_count - 1;
        }

        /// Connection.columnOrigins calls this for every ORDER BY key. The
        /// keys up to one that is no output column still describe the order.
        pub fn takeOrder(self: *Self, position: usize, output: ?usize, descending: bool) void {
            const index = output orelse {
                self.order_whole = false;
                return;
            };
            if (position != self.order_count or position >= max_order or index >= limit) {
                self.order_whole = false;
                return;
            }
            self.order[position] = @intCast(index + 1);
            self.descending[position] = descending;
            self.order_count += 1;
        }

        /// Whether the output columns of the column's table hold the whole
        /// key: a client that updates by half a key changes other rows.
        /// (SQL Server adds the missing key columns, hidden; RAMSQL does
        /// not change the statement's columns.)
        fn keyed(self: *const Self, column: *const Column) bool {
            if (column.flags & Flag.key == 0) return false;
            const table = &self.tables[column.table - 1];
            return @popCount(table.seen) == table.key_count;
        }

        /// The column's COLMETADATA flags. `browse`: with the key flag.
        pub fn flags(self: *const Self, index: usize, browse: bool) u16 {
            const column = &self.columns[index];
            return (column.flags & ~Flag.key) | (if (browse and self.keyed(column)) Flag.key else 0);
        }

        pub const View = struct {
            schema: []const u8,
            table: []const u8,
            name: []const u8,
            flags: u16,
            keyed: bool,
        };

        /// The table column behind output column `index`; null for an
        /// expression.
        pub fn view(self: *const Self, db: anytype, index: usize) ?View {
            const column = &self.columns[index];
            if (column.table == 0) return null;
            const table = &self.tables[column.table - 1];
            return .{
                .schema = schemaOf(db, table.namespace),
                .table = self.text(table.name_start, table.name_len),
                .name = self.text(column.name_start, column.name_len),
                .flags = column.flags,
                .keyed = self.keyed(column),
            };
        }

        /// The column's place among the ORDER BY keys and its direction.
        pub const Place = struct { position: usize, descending: bool };
        pub fn place(self: *const Self, index: usize) ?Place {
            for (self.order[0..self.order_count], 1..) |column, position| {
                if (column == index + 1) return .{ .position = position, .descending = self.descending[position - 1] };
            }
            return null;
        }

        /// TABNAME and COLINFO. `result`: the output names; `extra`: one
        /// more column that the session appended (ROWSTAT).
        pub fn writeTables(self: *const Self, writer: *Writer, db: anytype, result: anytype, extra: bool) Error!void {
            if (self.table_count == 0) return;
            var names_len: usize = 0;
            for (self.tables[0..self.table_count]) |*table| {
                names_len += 3 + (try wire.utf16Length(self.text(table.name_start, table.name_len))) * 2;
                const schema = schemaOf(db, table.namespace);
                if (qualified(schema)) names_len += 2 + (try wire.utf16Length(schema)) * 2;
            }
            var info_len: usize = if (extra) 3 else 0;
            for (0..self.count) |index| {
                info_len += 3;
                if (self.renamed(result, index)) |name| {
                    const units = try wire.utf16Length(name);
                    if (units > 255) return;
                    info_len += 1 + units * 2;
                }
            }
            // Both are optional: a client that gets neither treats the
            // columns as read only.
            if (names_len > 0xffff or info_len > 0xffff) return;
            try writer.byte(0xa4);
            try writer.number(names_len, 2);
            for (self.tables[0..self.table_count]) |*table| {
                const schema = schemaOf(db, table.namespace);
                try writer.byte(if (qualified(schema)) 2 else 1);
                if (qualified(schema)) try part(writer, schema);
                try part(writer, self.text(table.name_start, table.name_len));
            }
            try writer.byte(0xa5);
            try writer.number(info_len, 2);
            for (self.columns[0..self.count], 0..) |*column, index| {
                // The number is one byte; clients go by the order.
                try writer.byte(@truncate(index + 1));
                try writer.byte(column.table);
                const name = self.renamed(result, index);
                try writer.byte((if (column.table == 0) @as(u8, Status.expression) else 0) |
                    (if (self.keyed(column)) @as(u8, Status.key) else 0) |
                    (if (name != null) @as(u8, Status.different_name) else 0));
                if (name) |base| {
                    try writer.byte(@intCast(try wire.utf16Length(base)));
                    try writer.unicode(base);
                }
            }
            if (extra) try writer.bytes(&.{ @as(u8, @truncate(self.count + 1)), 0, Status.expression | Status.hidden });
        }

        /// ORDER: the output columns the rows are sorted by.
        pub fn writeOrder(self: *const Self, writer: *Writer) Error!void {
            if (self.order_count == 0) return;
            try writer.byte(0xa9);
            try writer.number(self.order_count * 2, 2);
            for (self.order[0..self.order_count]) |column| try writer.number(column, 2);
        }

        /// The base column's name when the output has another one.
        fn renamed(self: *const Self, result: anytype, index: usize) ?[]const u8 {
            const column = &self.columns[index];
            if (column.table == 0) return null;
            const name = self.text(column.name_start, column.name_len);
            return if (same(name, result.column_names[index].slice())) null else name;
        }

        fn part(writer: *Writer, name: []const u8) Error!void {
            try writer.number(try wire.utf16Length(name), 2);
            try writer.unicode(name);
        }
    };
}

fn same(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| if (left != right) return false;
    return true;
}

fn schemaOf(db: anytype, namespace: u32) []const u8 {
    return if (comptime @hasDecl(@TypeOf(db.*), "originSchema")) db.originSchema(namespace) else "";
}

/// Whether a name needs its schema: tables of the default schema and
/// temporary ones are found without.
fn qualified(schema: []const u8) bool {
    return schema.len != 0 and !same(schema, "public") and !same(schema, "pg_temp");
}
