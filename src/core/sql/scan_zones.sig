//! Zone maps of the committed scan projection (docs/SQL_ZONE_MAPS.md).
//!
//! Every column of a projected table keeps, for each zone of `zone_rows`
//! directory slots, the hull [low, high] of the integral/DATE values
//! published into the zone's live slots since the zone was last rebuilt.
//! Deletion and replacement never narrow a hull, so a hull always contains
//! every live non-NULL value of its zone: a comparison that no value of the
//! hull can pass rejects the zone, and one that every value of the hull
//! passes keeps every non-NULL row of it, without reading the values.
//! Unpublished (private, aborted) writes never touch a hull.
//!
//! Layout: column c, zone z holds low at `(c * zones + z) * 2` and high at the
//! next word, where zones = ceil(rows.len / zone_rows). An empty zone stores
//! low = maxInt(i64), high = minInt(i64).
/// The comparisons a hull can decide.
pub const Compare = enum { eq, ne, lt, le, gt, ge };

/// Sixteen 64-slot scan blocks.
pub const zone_rows: usize = 1024;
const empty_low: i64 = 0x7fffffffffffffff;
const empty_high: i64 = -0x8000000000000000;

pub fn zoneCount(rows: usize) usize {
    return rows / zone_rows + @intFromBool(rows % zone_rows != 0);
}

/// i64 words of the zone backing for `rows` slots and `columns` columns.
pub fn words(rows: usize, columns: usize) ?usize {
    const cells = @mulWithOverflow(zoneCount(rows), columns);
    if (cells[1] != 0) return null;
    const total = @mulWithOverflow(cells[0], 2);
    if (total[1] != 0) return null;
    return total[0];
}

inline fn at(zones: []const i64, rows: usize, column: usize, zone: usize) usize {
    _ = zones;
    return (column * zoneCount(rows) + zone) * 2;
}

/// Empties zones [first, end) of every column.
pub fn clear(zones: []i64, rows: usize, columns: usize, first: usize, end: usize) void {
    if (zones.len == 0 or first >= end) return;
    for (0..columns) |column| {
        var index = at(zones, rows, column, first);
        for (first..end) |_| {
            zones[index] = empty_low;
            zones[index + 1] = empty_high;
            index += 2;
        }
    }
}

/// Widens the hull of the zone holding `slot`.
pub inline fn add(zones: []i64, rows: usize, column: usize, slot: usize, value: i64) void {
    if (zones.len == 0) return;
    const index = at(zones, rows, column, slot / zone_rows);
    if (value < zones[index]) zones[index] = value;
    if (value > zones[index + 1]) zones[index + 1] = value;
}

/// Copies zones [0, count) of every column between tables of different
/// capacities.
pub fn copy(destination: []i64, destination_rows: usize, source: []const i64, source_rows: usize, columns: usize, count: usize) void {
    if (destination.len == 0 or source.len == 0 or count == 0) return;
    for (0..columns) |column| {
        const to = at(destination, destination_rows, column, 0);
        const from = at(source, source_rows, column, 0);
        @memcpy(destination[to..][0 .. count * 2], source[from..][0 .. count * 2]);
    }
}

pub const Outcome = enum { none, all, compare };

/// What the hull of the zone holding [start, start + count) proves about
/// `value op literal` for the zone's live non-NULL values. `high` is the
/// projection's scan_high; a block crossing a zone or outside the
/// published slots proves nothing.
pub fn outcome(zones: []const i64, rows: usize, high: usize, column: usize, start: usize, count: usize, op: Compare, literal: i64) Outcome {
    if (zones.len == 0 or count == 0 or start >= high or count > high - start) return .compare;
    const zone = start / zone_rows;
    if ((start + count - 1) / zone_rows != zone) return .compare;
    const index = at(zones, rows, column, zone);
    const low = zones[index];
    const top = zones[index + 1];
    if (low > top) return .none;
    return switch (op) {
        .eq => if (literal < low or literal > top) .none else if (low == top) .all else .compare,
        .ne => if (literal < low or literal > top) .all else if (low == top) .none else .compare,
        .lt => if (top < literal) .all else if (low >= literal) .none else .compare,
        .le => if (top <= literal) .all else if (low > literal) .none else .compare,
        .gt => if (low > literal) .all else if (top <= literal) .none else .compare,
        .ge => if (low >= literal) .all else if (top < literal) .none else .compare,
    };
}
