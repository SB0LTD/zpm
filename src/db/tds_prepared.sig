//! Prepared statements and API server cursors of one TDS session.
//!
//! The texts share one bounded arena, compacted when a statement goes. A
//! full arena refuses the new statement; it never drops one a client still
//! holds. A handle keeps no plan and no result: every execution runs the
//! statement text again.
//!
//! A cursor is an engine cursor (DECLARE ... CURSOR WITH HOLD) named after
//! its handle. The engine's cursors read a snapshot, which is SQL Server's
//! static, read-only cursor; that is what an open reports back.
const std = @import("std");
const wire = @import("tds_wire.sig");

pub const max_statements: usize = 512;
pub const text_bytes: usize = 65536;
pub const max_cursors: usize = 32;

pub const Statement = struct {
    handle: i32 = 0,
    start: u32 = 0,
    declarations_len: u32 = 0,
    statement_len: u32 = 0,
};

pub const unknown_rows: i64 = 0x7fffffff;

pub const Cursor = struct {
    handle: i32 = 0,
    /// Rows in the cursor; `unknown_rows` for a forward-only one, which
    /// is not counted.
    rows: i64 = unknown_rows,
    /// Static (it can be read in any order); else forward only.
    scrollable: bool = false,
    /// The row the engine's cursor is on (0: before the first); null:
    /// not known, the next read positions it.
    at: ?i64 = 0,
    /// The row the last fetch began at (0: before the first) and how many
    /// rows it asked for: where NEXT and PREVIOUS go from.
    first: i64 = 0,
    fetched: i64 = 0,
};

pub const Store = struct {
    statements: [max_statements]Statement = undefined,
    count: usize = 0,
    used: usize = 0,
    next_handle: i32 = 1,
    cursors: [max_cursors]Cursor = undefined,
    cursor_count: usize = 0,
    next_cursor: i32 = 180150003, // SQL Server's first API cursor handle
    text: [text_bytes]u8 = undefined,

    pub fn clear(self: *Store) void {
        self.count = 0;
        self.used = 0;
        self.cursor_count = 0;
    }

    pub fn add(self: *Store, declarations: []const u8, statement: []const u8) error{WorkspaceCapacity}!i32 {
        const length = declarations.len + statement.len;
        if (self.count == self.statements.len or length > self.text.len - self.used) return error.WorkspaceCapacity;
        const start = self.used;
        @memcpy(self.text[start..][0..declarations.len], declarations);
        @memcpy(self.text[start + declarations.len ..][0..statement.len], statement);
        const handle = self.next_handle;
        self.next_handle = if (handle == std.math.maxInt(i32)) 1 else handle + 1;
        self.statements[self.count] = .{ .handle = handle, .start = @intCast(start), .declarations_len = @intCast(declarations.len), .statement_len = @intCast(statement.len) };
        self.count += 1;
        self.used += length;
        return handle;
    }

    pub fn find(self: *const Store, handle: i64) ?Statement {
        for (self.statements[0..self.count]) |statement| if (statement.handle == handle) return statement;
        return null;
    }

    pub fn declarationText(self: *const Store, statement: Statement) []const u8 {
        return self.text[statement.start..][0..statement.declarations_len];
    }

    pub fn statementText(self: *const Store, statement: Statement) []const u8 {
        return self.text[statement.start + statement.declarations_len ..][0..statement.statement_len];
    }

    pub fn remove(self: *Store, handle: i64) bool {
        for (self.statements[0..self.count], 0..) |statement, index| {
            if (statement.handle != handle) continue;
            const length = statement.declarations_len + statement.statement_len;
            const end = statement.start + length;
            std.mem.copyForwards(u8, self.text[statement.start .. self.used - length], self.text[end..self.used]);
            self.used -= length;
            std.mem.copyForwards(Statement, self.statements[index .. self.count - 1], self.statements[index + 1 .. self.count]);
            self.count -= 1;
            for (self.statements[index..self.count]) |*later| later.start -= length;
            return true;
        }
        return false;
    }

    pub fn addCursor(self: *Store) error{WorkspaceCapacity}!*Cursor {
        if (self.cursor_count == self.cursors.len) return error.WorkspaceCapacity;
        const cursor = &self.cursors[self.cursor_count];
        cursor.* = .{ .handle = self.next_cursor };
        self.next_cursor = if (self.next_cursor == std.math.maxInt(i32)) 1 else self.next_cursor + 1;
        self.cursor_count += 1;
        return cursor;
    }

    pub fn findCursor(self: *Store, handle: i64) ?*Cursor {
        for (self.cursors[0..self.cursor_count]) |*cursor| if (cursor.handle == handle) return cursor;
        return null;
    }

    pub fn removeCursor(self: *Store, handle: i64) void {
        for (self.cursors[0..self.cursor_count], 0..) |cursor, index| {
            if (cursor.handle != handle) continue;
            self.cursor_count -= 1;
            self.cursors[index] = self.cursors[self.cursor_count];
            return;
        }
    }
};

/// The engine name of an API cursor.
pub fn appendCursorName(target: []u8, position: *usize, handle: i32) wire.Error!void {
    try wire.append(target, position, "sp_cursor_");
    try wire.appendNumber(target, position, @abs(handle));
}

/// Fetch types of sp_cursorfetch.
pub const Fetch = struct {
    pub const first = 0x1;
    pub const next = 0x2;
    pub const previous = 0x4;
    pub const last = 0x8;
    pub const absolute = 0x10;
    pub const relative = 0x20;
    pub const refresh = 0x80;
    pub const info = 0x100;
    /// PREVIOUS that does not slide down to row 1: fewer rows instead.
    pub const previous_exact = 0x200;
};

/// The first row (1-based) and row count a fetch reads; first == 0 or
/// past the end: none.
pub const Window = struct { first: i64, count: i64 };

/// Null: a fetch type this server does not have (by keyset row).
pub fn window(cursor: *const Cursor, fetch: i64, row: i64, count: i64) ?Window {
    if (count < 0) return null;
    const width = @min(count, cursor.rows);
    return switch (fetch) {
        // A count of 0 only moves the cursor: before the first row, or
        // past the last one.
        Fetch.first => .{ .first = @intFromBool(count != 0), .count = width },
        Fetch.next => .{ .first = @max(1, cursor.first +| cursor.fetched), .count = width },
        Fetch.previous => blk: {
            // Before the first row stays before it; a short step back
            // from row 3 by 5 is rows 1 to 5, as ODBC defines it.
            if (cursor.first <= 1) break :blk .{ .first = 0, .count = 0 };
            break :blk .{ .first = @max(1, cursor.first -| count), .count = width };
        },
        Fetch.previous_exact => blk: {
            const first = @max(1, cursor.first -| count);
            break :blk .{ .first = if (cursor.first <= 1) 0 else first, .count = @max(0, cursor.first - first) };
        },
        Fetch.last => .{ .first = @max(1, cursor.rows - width + 1), .count = width },
        Fetch.absolute => blk: {
            const first = if (row >= 0) row else cursor.rows +| row +| 1;
            break :blk .{ .first = @max(0, first), .count = if (first <= 0) 0 else width };
        },
        Fetch.relative => blk: {
            const first = cursor.first +| row;
            break :blk .{ .first = @max(0, first), .count = if (first <= 0) 0 else width };
        },
        Fetch.refresh => .{ .first = cursor.first, .count = @min(cursor.fetched, cursor.rows) },
        else => null,
    };
}
