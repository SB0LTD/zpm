//! Top-N for ORDER BY ... LIMIT over projected rows (Layer 0).
//!
//! A grouped block whose ORDER BY carries a LIMIT keeps OFFSET + LIMIT
//! projected rows in a max-heap of row handles plus one spare row, all in
//! caller-owned workspace: a group that does not beat the heap's worst row
//! is projected into the spare and dropped, one that does takes the worst
//! row's place and hands its cells back as the next spare. Nothing is
//! allocated and the groups are never sorted by key.
//!
//! The written operator hands the groups to ORDER BY in group-key order and
//! sorts them stably, so rows equal on every ORDER BY key leave in key
//! order. Each heap row therefore carries its group's key cells after the
//! projected columns, and the order breaks ties on them: the heap keeps the
//! same rows, and they leave in the same order, as a full stable sort over
//! all groups followed by OFFSET and LIMIT.
//!
//! The joined top-N over rows (no grouping) uses `beats` to evaluate only
//! the ORDER BY columns of a row before deciding whether the rest of its
//! projection is needed at all (late materialisation).
const sort = @import("sort.sig");

/// Most rows (OFFSET + LIMIT) a grouped top-N keeps; beyond, every group
/// is projected and sorted as before.
pub const group_capacity: u64 = 4096;

/// `Base.order` compares the SQL sort keys of two projected rows; equal
/// rows are ordered by the `tie_width` cells at `tie_column` (the group's
/// key cells, compared like the grouping operator's key sort).
pub fn TieBroken(comptime Base: type, comptime Cell: type, comptime compare: fn (*const Cell, *const Cell) i8) type {
    return struct {
        base: Base,
        cells: [*]const Cell,
        tie_column: usize,
        tie_width: usize,

        const Self = @This();

        pub fn order(self: *const Self, a: u32, b: u32) !i8 {
            const result = try self.base.order(a, b);
            if (result != 0) return result;
            for (0..self.tie_width) |column| {
                const compared = compare(&self.cells[a + self.tie_column + column], &self.cells[b + self.tie_column + column]);
                if (compared != 0) return compared;
            }
            return 0;
        }
    };
}

/// Offers `candidate` to the heap of `used` handles out of `heap.len`.
/// Returns the handle whose storage is free again: the candidate itself
/// while the heap fills or when it is rejected, else the evicted root.
pub fn offer(heap: []u32, used: *usize, candidate: u32, context: anytype) !u32 {
    return sort.offerTopKSlot(heap, used, candidate, context);
}

/// Whether a candidate whose sort keys are written could enter a full
/// heap: strictly better than the worst row kept. A row equal to the root
/// on every key arrives later in scan order, so it loses its tie.
pub fn beats(heap: []const u32, used: usize, candidate: u32, context: anytype) !bool {
    if (used < heap.len) return true;
    if (heap.len == 0) return false;
    return (try context.order(candidate, heap[0])) < 0;
}

/// Restores ascending order of the kept handles (the heap holds them
/// worst-first) using `scratch` (at least `items.len` entries).
pub fn sortKept(items: []u32, scratch: []u32, context: anytype) !void {
    _ = try sort.mergeSort(items, scratch, context);
}
