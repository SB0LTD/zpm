//! The binary prepared statements of one MySQL connection, in fixed storage.
//!
//! - `heap` holds each statement's parameter types and text, one after the
//!   other; closing a statement moves the later ones down.
//! - `long` holds COM_STMT_SEND_LONG_DATA values until their EXECUTE, one
//!   entry per statement and parameter.
//! - `rows` holds the encoded rows of open read-only cursors, so a cursor
//!   stays readable whatever the connection runs meanwhile.
//! - `sql` holds the statement text of the running EXECUTE, or the UTF-8
//!   form of a latin1 client's query: the engine reads it until the last
//!   row is sent.
//!
//! A full region refuses one request with MySQL's error for it; nothing
//! here is cached, planned or shared between statements.
const std = @import("std");
const values = @import("mysql_values.sig");

pub const capacity = 256;
pub const heap_bytes = 192 * 1024;
pub const long_bytes = 64 * 1024;
pub const rows_bytes = 192 * 1024;
/// The engine's longest statement text.
pub const sql_bytes = 65536;

pub const Slot = struct {
    used: bool = false,
    /// Distinguishes the statements that used this slot one after another.
    generation: u32 = 0,
    start: u32 = 0,
    text_len: u32 = 0,
    parameters: u16 = 0,
    /// EXECUTE has sent the parameter types (new-params-bound).
    bound: bool = false,
    /// A long parameter did not fit: the next EXECUTE reports it.
    long_failed: bool = false,
    cursor: bool = false,
    cursor_start: u32 = 0,
    cursor_len: u32 = 0,
    cursor_at: u32 = 0,

    fn bytes(self: *const Slot) usize {
        return @as(usize, self.parameters) * 2 + self.text_len;
    }
};

/// A long value: this header, then its bytes.
const Long = struct { slot: u16, parameter: u16, len: u32 };
const long_header = 8;

pub const Store = struct {
    slots: [capacity]Slot = @splat(.{}),
    heap_used: usize = 0,
    long_used: usize = 0,
    rows_used: usize = 0,
    heap: [heap_bytes]u8 = undefined,
    long: [long_bytes]u8 = undefined,
    rows: [rows_bytes]u8 = undefined,
    sql: [sql_bytes]u8 = undefined,

    /// Forgets every statement, as COM_RESET_CONNECTION does. Ids of the
    /// dropped statements stay unknown.
    pub fn clear(self: *Store) void {
        for (&self.slots) |*slot| if (slot.used) {
            slot.* = .{ .generation = slot.generation +% 1 };
        };
        self.heap_used = 0;
        self.long_used = 0;
        self.rows_used = 0;
    }

    pub fn id(self: *const Store, slot: *const Slot) u32 {
        const index: u32 = @intCast(self.indexOf(slot));
        return (slot.generation % (0xffffffff / capacity)) * capacity + index + 1;
    }

    fn indexOf(self: *const Store, slot: *const Slot) usize {
        return (@intFromPtr(slot) - @intFromPtr(&self.slots)) / @sizeOf(Slot);
    }

    pub fn find(self: *Store, statement: u32) ?*Slot {
        if (statement == 0) return null;
        const slot = &self.slots[(statement - 1) % capacity];
        return if (slot.used and self.id(slot) == statement) slot else null;
    }

    /// Keeps `source`. Null: every slot or the text region is full.
    pub fn open(self: *Store, source: []const u8, parameters: u16) ?*Slot {
        const slot = for (&self.slots) |*candidate| {
            if (!candidate.used) break candidate;
        } else return null;
        const size = @as(usize, parameters) * 2 + source.len;
        if (size > heap_bytes - self.heap_used) return null;
        slot.* = .{ .used = true, .generation = slot.generation, .start = @intCast(self.heap_used), .text_len = @intCast(source.len), .parameters = parameters };
        @memcpy(self.heap[self.heap_used + @as(usize, parameters) * 2 ..][0..source.len], source);
        self.heap_used += size;
        return slot;
    }

    pub fn close(self: *Store, slot: *Slot) void {
        self.dropCursor(slot);
        self.dropLong(slot);
        const start: usize = slot.start;
        const size = slot.bytes();
        std.mem.copyForwards(u8, self.heap[start .. self.heap_used - size], self.heap[start + size .. self.heap_used]);
        self.heap_used -= size;
        for (&self.slots) |*other| if (other.used and other.start > slot.start) {
            other.start -= @intCast(size);
        };
        slot.* = .{ .generation = slot.generation +% 1 };
    }

    pub fn text(self: *const Store, slot: *const Slot) []const u8 {
        return self.heap[slot.start + @as(usize, slot.parameters) * 2 ..][0..slot.text_len];
    }

    fn types(self: *Store, slot: *const Slot) []u8 {
        return self.heap[slot.start..][0 .. @as(usize, slot.parameters) * 2];
    }

    // ---- long data -----------------------------------------------------

    fn longAt(self: *const Store, at: usize) Long {
        const header = self.long[at..][0..long_header];
        return .{
            .slot = std.mem.readInt(u16, header[0..2], .little),
            .parameter = std.mem.readInt(u16, header[2..4], .little),
            .len = std.mem.readInt(u32, header[4..8], .little),
        };
    }

    fn findLong(self: *const Store, slot: *const Slot, parameter: u16) ?usize {
        const index = self.indexOf(slot);
        var at: usize = 0;
        while (at < self.long_used) {
            const entry = self.longAt(at);
            if (entry.slot == index and entry.parameter == parameter) return at;
            at += long_header + entry.len;
        }
        return null;
    }

    /// Appends `bytes` to a parameter's long value (possibly empty).
    pub fn addLong(self: *Store, slot: *Slot, parameter: u16, bytes: []const u8) void {
        if (slot.long_failed) return;
        const known = self.findLong(slot, parameter);
        const needed = bytes.len + (if (known == null) @as(usize, long_header) else 0);
        if (needed > long_bytes - self.long_used) {
            slot.long_failed = true;
            return;
        }
        const at = known orelse blk: {
            const header = self.long[self.long_used..][0..long_header];
            std.mem.writeInt(u16, header[0..2], @intCast(self.indexOf(slot)), .little);
            std.mem.writeInt(u16, header[2..4], parameter, .little);
            std.mem.writeInt(u32, header[4..8], 0, .little);
            self.long_used += long_header;
            break :blk self.long_used - long_header;
        };
        const entry = self.longAt(at);
        const end = at + long_header + entry.len;
        // Values after this one move up: parameters may be sent in turns.
        std.mem.copyBackwards(u8, self.long[end + bytes.len .. self.long_used + bytes.len], self.long[end..self.long_used]);
        @memcpy(self.long[end..][0..bytes.len], bytes);
        std.mem.writeInt(u32, self.long[at + 4 ..][0..4], @intCast(entry.len + bytes.len), .little);
        self.long_used += bytes.len;
    }

    /// Drops the statement's long values (after EXECUTE, RESET and CLOSE).
    pub fn dropLong(self: *Store, slot: *Slot) void {
        slot.long_failed = false;
        const index = self.indexOf(slot);
        var at: usize = 0;
        while (at < self.long_used) {
            const entry = self.longAt(at);
            const size = long_header + @as(usize, entry.len);
            if (entry.slot != index) {
                at += size;
                continue;
            }
            std.mem.copyForwards(u8, self.long[at .. self.long_used - size], self.long[at + size .. self.long_used]);
            self.long_used -= size;
        }
    }

    // ---- cursors -------------------------------------------------------

    /// Free room for the encoded rows of a cursor about to open.
    pub fn cursorRoom(self: *Store) []u8 {
        return self.rows[self.rows_used..];
    }

    /// Opens the cursor over the first `size` bytes of cursorRoom().
    pub fn openCursor(self: *Store, slot: *Slot, size: usize) void {
        slot.cursor = true;
        slot.cursor_start = @intCast(self.rows_used);
        slot.cursor_len = @intCast(size);
        slot.cursor_at = 0;
        self.rows_used += size;
    }

    pub fn dropCursor(self: *Store, slot: *Slot) void {
        if (!slot.cursor) return;
        const start: usize = slot.cursor_start;
        const size: usize = slot.cursor_len;
        std.mem.copyForwards(u8, self.rows[start .. self.rows_used - size], self.rows[start + size .. self.rows_used]);
        self.rows_used -= size;
        // An empty cursor may share its start with the next one.
        if (size != 0) for (&self.slots) |*other| if (other.cursor and other.cursor_start > slot.cursor_start) {
            other.cursor_start -= @intCast(size);
        };
        slot.cursor = false;
    }

    /// The payload of the cursor's next row, or null at its end.
    pub fn nextRow(self: *const Store, slot: *Slot) ?[]const u8 {
        if (slot.cursor_at >= slot.cursor_len) return null;
        const at: usize = @as(usize, slot.cursor_start) + slot.cursor_at;
        const size: usize = std.mem.readInt(u24, self.rows[at..][0..3], .little);
        slot.cursor_at += @intCast(size + 4);
        return self.rows[at + 4 ..][0..size];
    }

    // ---- execution -----------------------------------------------------

    /// Renders the statement with an EXECUTE packet's values (from the NULL
    /// bitmap on) into `out`.
    pub fn render(self: *Store, slot: *Slot, payload: []const u8, out: *values.Text, options: values.Options) values.Error!void {
        const count: usize = slot.parameters;
        var nulls: []const u8 = "";
        var position: usize = 0;
        if (count != 0) {
            const bitmap = (count + 7) / 8;
            if (payload.len < bitmap + 1) return error.MalformedPacket;
            nulls = payload[0..bitmap];
            position = bitmap + 1;
            if (payload[bitmap] != 0) {
                const sent = self.types(slot);
                if (sent.len > payload.len - position) return error.MalformedPacket;
                @memcpy(sent, payload[position..][0..sent.len]);
                position += sent.len;
                slot.bound = true;
            } else if (!slot.bound) return error.InvalidParameterValue;
        }
        const source = self.text(slot);
        const sent = self.types(slot);
        var scan: values.Scanner = .{ .source = source, .backslash = options.backslash };
        var copied: usize = 0;
        var index: u16 = 0;
        while (scan.next()) |mark| {
            if (mark.kind != .placeholder) continue;
            if (index == count) return error.MalformedPacket;
            try out.add(source[copied..mark.at]);
            copied = mark.at + 1;
            // Spaces keep the literal apart from the text around it.
            try out.byte(' ');
            const kind = sent[@as(usize, index) * 2];
            if (self.findLong(slot, index)) |at| {
                const entry = self.longAt(at);
                try values.stringLiteral(out, self.long[at + long_header ..][0..entry.len], kind, options);
            } else if (((nulls[index / 8] >> @intCast(index % 8)) & 1) != 0) {
                try out.add("NULL");
            } else try values.parameter(out, kind, (sent[@as(usize, index) * 2 + 1] & 0x80) != 0, payload, &position, options);
            try out.byte(' ');
            index += 1;
        }
        try out.add(source[copied..]);
    }

    /// The statement with `stand_in` for every parameter: what PREPARE
    /// describes before the values are known.
    pub fn renderWith(source: []const u8, stand_in: []const u8, backslash: bool, out: *values.Text) values.Error!void {
        var scan: values.Scanner = .{ .source = source, .backslash = backslash };
        var copied: usize = 0;
        while (scan.next()) |mark| {
            if (mark.kind != .placeholder) continue;
            try out.add(source[copied..mark.at]);
            try out.add(stand_in);
            copied = mark.at + 1;
        }
        try out.add(source[copied..]);
    }
};
