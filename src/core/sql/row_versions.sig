//! Versions of composite types (Layer 0, round 22 rowver lane), after
//! PostgreSQL 18.7's attribute versions (src/backend/catalog/README.attver.md,
//! heaptuple.c heap_datum_check). See docs/SQL_COMPOSITE_VERSIONS.md.
//!
//! A row type's history lists its attributes in creation order, dropped ones
//! too, as runs: count u8, flags u8 (1: dropped, 2: step), version u32 LE,
//! when dropped the stamp of the drop u32 LE and with a step a u8 that each
//! attribute's version is above the one before (columns added one by one). A
//! type without a history has version 0 throughout and has dropped nothing.
//!
//! A record value of a named type carries the stamp it was formed with
//! (record.sig): the type's version and its newest drop.
const types = @import("types.sig");
const Error = types.Error;

/// What a value was formed with: the version of the type's last attribute and
/// the type's newest drop (0: none).
pub const Stamp = struct {
    version: u32 = 0,
    dropped: u32 = 0,

    pub fn eql(a: Stamp, b: Stamp) bool {
        return a.version == b.version and a.dropped == b.dropped;
    }
};

pub const Attribute = struct {
    version: u32 = 0,
    /// The stamp of its drop (0: live).
    dropped: u32 = 0,
};

/// MaxHeapAttributeNumber: attributes of one type, dropped ones included.
pub const max_attributes: usize = 1600;
const dropped_flag: u8 = 1;
const step_flag: u8 = 2;

/// The bytes of a run with these flags.
fn runBytes(flags: u8) usize {
    return @as(usize, 6) + (if (flags & dropped_flag != 0) @as(usize, 4) else 0) + @intFromBool(flags & step_flag != 0);
}

fn word(bytes: []const u8) u32 {
    var value: u32 = 0;
    for (bytes[0..4], 0..) |byte, index| value |= @as(u32, byte) << @intCast(index * 8);
    return value;
}

/// Reads a history's attributes in order.
pub const Reader = struct {
    bytes: []const u8,
    left: u8 = 0,
    step: u8 = 0,
    current: Attribute = .{},

    pub fn next(self: *Reader) ?Attribute {
        while (self.left == 0) {
            if (self.bytes.len < 6) return null;
            const flags = self.bytes[1];
            const size = runBytes(flags);
            if (self.bytes.len < size) return null;
            self.left = self.bytes[0];
            self.step = if (flags & step_flag != 0) self.bytes[size - 1] else 0;
            self.current = .{ .version = word(self.bytes[2..]), .dropped = if (flags & dropped_flag != 0) word(self.bytes[6..]) else 0 };
            self.bytes = self.bytes[size..];
        }
        self.left -= 1;
        const attribute = self.current;
        self.current.version +%= self.step;
        return attribute;
    }
};

pub const Writer = struct {
    out: []u8,
    len: usize = 0,
    run: Attribute = .{},
    step: u8 = 0,
    count: u8 = 0,

    pub fn add(self: *Writer, attribute: Attribute) Error!void {
        if (self.count != 0 and self.count != 255 and self.run.dropped == attribute.dropped and attribute.version >= self.run.version) {
            const ahead = attribute.version - self.run.version;
            if (self.count == 1 and ahead <= 255) self.step = @intCast(ahead);
            if (ahead == @as(u32, self.step) * self.count) {
                self.count += 1;
                return;
            }
        }
        try self.flush();
        self.run = attribute;
        self.step = 0;
        self.count = 1;
    }

    fn flush(self: *Writer) Error!void {
        if (self.count == 0) return;
        const flags: u8 = (if (self.run.dropped != 0) dropped_flag else 0) | (if (self.step != 0 and self.count > 1) step_flag else 0);
        const size = runBytes(flags);
        if (size > self.out.len - self.len) return error.TextCapacity;
        const entry = self.out[self.len..][0..size];
        entry[0] = self.count;
        entry[1] = flags;
        if (flags & step_flag != 0) entry[size - 1] = self.step;
        for (0..4) |index| entry[2 + index] = @truncate(self.run.version >> @intCast(index * 8));
        if (self.run.dropped != 0) for (0..4) |index| {
            entry[6 + index] = @truncate(self.run.dropped >> @intCast(index * 8));
        };
        self.len += size;
        self.count = 0;
    }

    pub fn finish(self: *Writer) Error![]u8 {
        try self.flush();
        return self.out[0..self.len];
    }
};

/// The history of a type whose `count` attributes all have `version`.
pub const uniform_bytes: usize = 6 * (max_attributes / 255 + 1);
pub fn uniform(count: usize, version: u32, out: *[uniform_bytes]u8) Error![]u8 {
    var writer: Writer = .{ .out = out };
    for (0..count) |_| try writer.add(.{ .version = version });
    return writer.finish();
}

/// The stamp a value formed now carries.
pub fn stampOf(history: []const u8) Stamp {
    var reader: Reader = .{ .bytes = history };
    var out: Stamp = .{};
    while (reader.next()) |attribute| {
        out.version = attribute.version;
        out.dropped = @max(out.dropped, attribute.dropped);
    }
    return out;
}

/// The greatest stamp a history names (replay keeps the counter above it).
pub fn newest(history: []const u8) u32 {
    var reader: Reader = .{ .bytes = history };
    var out: u32 = 0;
    while (reader.next()) |attribute| out = @max(out, @max(attribute.version, attribute.dropped));
    return out;
}

/// Whether `bytes` is a well-formed history (of `live` live attributes) with
/// versions that never decrease.
pub fn valid(bytes: []const u8, live: ?usize) bool {
    var at: usize = 0;
    var total: usize = 0;
    var alive: usize = 0;
    var last: u32 = 0;
    while (at < bytes.len) {
        if (bytes.len - at < 6 or bytes[at] == 0 or bytes[at + 1] > dropped_flag | step_flag) return false;
        const is_dropped = bytes[at + 1] & dropped_flag != 0;
        const size = runBytes(bytes[at + 1]);
        if (bytes.len - at < size) return false;
        const version = word(bytes[at + 2 ..]);
        if (version < last or (is_dropped and word(bytes[at + 6 ..]) == 0)) return false;
        const step: u32 = if (bytes[at + 1] & step_flag != 0) bytes[at + size - 1] else 0;
        if (step == 0 and bytes[at + 1] & step_flag != 0) return false;
        const ahead = step * (bytes[at] - 1);
        if (version > 0xffff_ffff - ahead) return false;
        last = version + ahead;
        total += bytes[at];
        if (!is_dropped) alive += bytes[at];
        at += size;
    }
    return (live == null or alive == live.?) and total <= max_attributes;
}

pub const Verdict = enum {
    /// The value has today's attributes.
    current,
    /// Readable: Mapping gives each attribute's field.
    older,
    /// 55000-class errors of heap_datum_version_mismatch_error.
    altered,
    outdated,
};

/// datum_attribute_version_ok over a value of `fields` fields formed with
/// `stamp`. `live`: the type's live attributes.
pub fn check(history: []const u8, live: usize, stamp: Stamp, fields: usize) Verdict {
    if (history.len == 0) {
        if (stamp.version != 0 or stamp.dropped != 0) return .outdated;
        return if (fields == live) .current else if (fields < live) .older else .outdated;
    }
    const now = stampOf(history);
    if (now.eql(stamp) and fields == live) return .current;
    // No attributes: always safe.
    if (fields == 0) return .older;
    // The attributes of the type the value was formed with: its fields and
    // those dropped by then.
    var total: usize = 0;
    var gone: usize = 0;
    var seen = stamp.dropped == 0;
    var reader: Reader = .{ .bytes = history };
    while (reader.next()) |attribute| {
        total += 1;
        if (attribute.dropped == 0 or attribute.dropped > stamp.dropped) continue;
        gone += 1;
        if (attribute.dropped == stamp.dropped) seen = true;
    }
    const natts = fields + gone;
    const compared = if (natts < total) versionAt(history, natts - 1) else now.version;
    if (stamp.version != compared) return if (stamp.version < compared) .altered else .outdated;
    // A drop that was rolled back, or more attributes than the type has.
    if (!seen or natts > total) return .outdated;
    return .older;
}

fn versionAt(history: []const u8, index: usize) u32 {
    var reader: Reader = .{ .bytes = history };
    var at: usize = 0;
    while (reader.next()) |attribute| : (at += 1) if (at == index) return attribute.version;
    return 0;
}

/// Walks today's live attributes of a readable value (.older): for each, does
/// the value hold a field, and how many of its fields to pass over first.
pub const Mapping = struct {
    reader: Reader,
    stamp: Stamp,
    /// Fields of the value not yet passed.
    fields: usize,
    plain: bool,

    pub const Step = struct { skip: usize, present: bool };

    pub fn init(history: []const u8, stamp: Stamp, fields: usize) Mapping {
        return .{ .reader = .{ .bytes = history }, .stamp = stamp, .fields = fields, .plain = history.len == 0 };
    }

    /// The next live attribute.
    pub fn next(self: *Mapping) Step {
        var skip: usize = 0;
        while (!self.plain) {
            const attribute = self.reader.next() orelse return .{ .skip = skip, .present = false };
            if (attribute.dropped == 0) break;
            // Dropped before the value was formed: it has no field.
            if (attribute.dropped <= self.stamp.dropped or self.fields == 0) continue;
            self.fields -= 1;
            skip += 1;
        }
        const present = self.fields != 0;
        if (present) self.fields -= 1;
        return .{ .skip = skip, .present = present };
    }
};

/// One live attribute of the type after an ALTER: the live attribute it was
/// (null: a new one) and whether its type changed.
pub const Change = struct { from: ?usize, retyped: bool = false };

/// The history after an ALTER with stamp `stamp`, into `out`. `before`: the
/// live attributes there were; `changes` lists today's in order, kept ones
/// before new ones. A retyped attribute's version and every later one's
/// becomes the stamp.
pub fn evolve(history: []const u8, before: usize, changes: []const Change, stamp: u32, out: []u8) Error![]u8 {
    var writer: Writer = .{ .out = out };
    var reader: Reader = .{ .bytes = history };
    var live: usize = 0;
    var kept: usize = 0;
    var bumped = false;
    var total: usize = 0;
    while (true) {
        var attribute: Attribute = .{};
        if (history.len != 0) {
            attribute = reader.next() orelse break;
        } else if (live == before) break;
        total += 1;
        if (attribute.dropped == 0) {
            if (kept < changes.len and changes[kept].from == live) {
                bumped = bumped or changes[kept].retyped;
                kept += 1;
            } else attribute.dropped = stamp;
            live += 1;
        }
        if (bumped) attribute.version = stamp;
        try writer.add(attribute);
    }
    for (changes[kept..]) |*change| {
        if (change.from != null) return error.UnsupportedStatement;
        total += 1;
        try writer.add(.{ .version = stamp });
    }
    if (total > max_attributes) return error.ColumnCapacity;
    return writer.finish();
}
