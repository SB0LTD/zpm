//! The summary lattice of exact fact summaries (docs/SQL_FACT_SUMMARIES.md).
//!
//! A summary holds dense planes of exact partial aggregates over the product
//! of up to three dictionaries' ordinals. This file owns that cell layout and
//! every fold over it, so the code that builds, maintains or reads planes
//! (exec.sig) never computes a cell offset itself:
//!
//! - `Shape` names a cell by its ordinals, the last axis innermost.
//! - `fold` maps every cell through one group map per axis and merges its
//!   rows and measures into the group: a query's GROUP BY over class
//!   columns, and equally a roll-up of a finer summary into a coarser one
//!   (the group of a fine cell is then the coarse cell). Nothing here reads
//!   the fact table.
//! - `foldPivot` folds per-axis CASE masks into conditional sums.
//! - `foldBits` ORs presence rows (one bit per value of a fact column) into
//!   per-group bitmaps, which COUNT(DISTINCT) counts.
//!
//! Exactness rests on the caller: a group map must be constant on every
//! ordinal of its dictionary (exec.sig `factDictionaryFits`), and a roll-up
//! map must send every key of a fine ordinal to one coarse ordinal
//! (`factCoarsens`). Every fold is pure integer arithmetic over planes whose
//! subset sums were proven to fit i64 when the summary was built.
//! Nothing is allocated.

pub const absent: u32 = 0xffffffff;
pub const max_axes = 3;

/// Dense cells over up to three axes of ordinals, the last innermost.
pub const Shape = struct {
    counts: [max_axes]usize = .{ 1, 1, 1 },

    pub fn cells(shape: Shape) usize {
        return shape.counts[0] * shape.counts[1] * shape.counts[2];
    }

    pub inline fn cell(shape: Shape, first: usize, second: usize, third: usize) usize {
        return (first * shape.counts[1] + second) * shape.counts[2] + third;
    }
};

pub const Kind = enum { count, sum, min, max };

pub fn identity(kind: Kind) i64 {
    return switch (kind) {
        .min => @import("std").math.maxInt(i64),
        .max => @import("std").math.minInt(i64),
        else => 0,
    };
}

pub inline fn merge(kind: Kind, left: i64, right: i64) i64 {
    return switch (kind) {
        .count, .sum => left + right,
        .min => @min(left, right),
        .max => @max(left, right),
    };
}

/// One measure plane folded into one output array indexed by group.
pub const Measure = struct {
    kind: Kind,
    value: []const i64,
    /// For SUM(a - b): the plane of b.
    subtract: ?[]const i64 = null,
    out: []i64,
};

/// An axis of a fold: each ordinal's group number (absent drops the cell)
/// and the stride that number takes in the output group.
pub const Axis = struct {
    groups: ?[]const u32 = null,
    stride: usize = 0,

    inline fn at(axis: Axis, ordinal: usize) u32 {
        return if (axis.groups) |groups| groups[ordinal] else 0;
    }
};

/// Folds every cell with rows into the group the axes choose. `rows`
/// receives the row counts. Returns the rows folded.
pub fn fold(shape: Shape, counts: []const i64, axes: [max_axes]Axis, rows: []i64, measures: []const Measure) i64 {
    var folded: i64 = 0;
    for (0..shape.counts[0]) |first| {
        const a = axes[0].at(first);
        if (a == absent) continue;
        const base_a = @as(usize, a) * axes[0].stride;
        for (0..shape.counts[1]) |second| {
            const b = axes[1].at(second);
            if (b == absent) continue;
            const base_b = base_a + @as(usize, b) * axes[1].stride;
            const row = shape.cell(first, second, 0);
            for (0..shape.counts[2]) |third| {
                const cell = row + third;
                const count = counts[cell];
                if (count == 0) continue;
                const c = axes[2].at(third);
                if (c == absent) continue;
                const group = base_b + @as(usize, c) * axes[2].stride;
                rows[group] += count;
                folded += count;
                for (measures) |measure| {
                    const value = if (measure.subtract) |other| measure.value[cell] - other[cell] else measure.value[cell];
                    measure.out[group] = merge(measure.kind, measure.out[group], value);
                }
            }
        }
    }
    return folded;
}

/// The layout of PivotFold's group rows: `rows`, `total`, one conditional
/// sum per CASE arm, then `member_words` of DISTINCT presence.
pub const PivotRows = struct {
    words: []u64,
    row_words: usize,
    sum_words: usize,
};

/// Folds a two-axis summary into pivot rows. `groups` maps the group
/// axis's ordinals to output rows; `masks` maps the condition axis's
/// ordinals to the set of CASE arms that hold (absent: WHERE rejects).
/// `amounts` is the summed column's plane. Presence rows, when given, hold
/// `presence_words` per cell and are ORed at `sum_words`.
pub fn foldPivot(shape: Shape, counts: []const i64, amounts: []const i64, group_axis: usize, groups: []const u32,
    masks: []const u32, out: PivotRows, presence: ?[]const u64, presence_words: usize) i64 {
    var folded: i64 = 0;
    for (0..shape.counts[0]) |first| {
        for (0..shape.counts[1]) |second| {
            const cell = shape.cell(first, second, 0);
            const count = counts[cell];
            if (count == 0) continue;
            const group = groups[if (group_axis == 0) first else second];
            const mask = masks[if (group_axis == 0) second else first];
            if (group == absent or mask == absent) continue;
            const record = out.words[@as(usize, group) * out.row_words ..][0..out.row_words];
            const amount = amounts[cell];
            record[0] +%= @bitCast(count);
            record[1] +%= @bitCast(amount);
            var conditions = mask;
            while (conditions != 0) {
                const bit = @ctz(conditions);
                conditions &= conditions - 1;
                record[@as(usize, bit) + 2] +%= @bitCast(amount);
            }
            if (presence) |bits| {
                for (record[out.sum_words..][0..presence_words], bits[cell * presence_words ..][0..presence_words]) |*word, add| word.* |= add;
            }
            folded += count;
        }
    }
    return folded;
}

/// ORs presence rows into per-group bitmaps. `bits` holds `row_words` per
/// cell of a summary over `shape`; group `g`'s bitmap starts at
/// `g * out_words + out_offset` in `out`.
pub fn foldBits(shape: Shape, bits: []const u64, row_words: usize, axes: [max_axes]Axis, out: []u64, out_words: usize, out_offset: usize) void {
    for (0..shape.counts[0]) |first| {
        const a = axes[0].at(first);
        if (a == absent) continue;
        for (0..shape.counts[1]) |second| {
            const b = axes[1].at(second);
            if (b == absent) continue;
            for (0..shape.counts[2]) |third| {
                const c = axes[2].at(third);
                if (c == absent) continue;
                const group = @as(usize, a) * axes[0].stride + @as(usize, b) * axes[1].stride + @as(usize, c) * axes[2].stride;
                const cell = shape.cell(first, second, third);
                for (out[group * out_words + out_offset ..][0..row_words], bits[cell * row_words ..][0..row_words]) |*word, add| word.* |= add;
            }
        }
    }
}
