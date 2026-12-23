//! Stable bottom-up merge sort over u32 index arrays (Layer 0, design §4.9).
//! The caller supplies the scratch array (at least items.len entries) from
//! its own workspace; nothing is allocated. `context.order(a, b)` returns
//! <0, 0 or >0 and may fail (the sort stops and `items` is left permuted
//! but complete). At most n * ceil(log2 n) comparisons are made.
const types = @import("types.sig");

/// Keep the best items.len handles in a max-heap. The caller's comparator
/// includes a stable ordinal when equal keys must retain scan order. Empty
/// storage accepts nothing; comparison errors leave only private scratch dirty.
pub fn offerTopK(items: []u32, used: *usize, candidate: u32, context: anytype) types.Error!void {
    _ = try offerTopKSlot(items, used, candidate, context);
}

/// Same heap operation, returning the old root when replaced, or candidate
/// when rejected/filling. Once full, that returned handle can be reused for
/// caller-owned cached key storage. No key records move with heap handles.
pub fn offerTopKSlot(items: []u32, used: *usize, candidate: u32, context: anytype) types.Error!u32 {
    if (items.len == 0) return candidate;
    if (used.* < items.len) {
        var child = used.*;
        used.* += 1;
        items[child] = candidate;
        while (child != 0) {
            const parent = (child - 1) / 2;
            if (try context.order(items[child], items[parent]) <= 0) break;
            const swap = items[parent];
            items[parent] = items[child];
            items[child] = swap;
            child = parent;
        }
        return candidate;
    }
    if (try context.order(candidate, items[0]) >= 0) return candidate;
    const removed = items[0];
    items[0] = candidate;
    var parent: usize = 0;
    while (parent * 2 + 1 < items.len) {
        var child = parent * 2 + 1;
        if (child + 1 < items.len and try context.order(items[child + 1], items[child]) > 0) child += 1;
        if (try context.order(items[parent], items[child]) >= 0) break;
        const swap = items[parent];
        items[parent] = items[child];
        items[child] = swap;
        parent = child;
    }
    return removed;
}

/// PostgreSQL's bounded sort (tuplesort.c, a Sort under LIMIT): once more
/// than twice the bound's tuples have arrived, make_bounded_heap offers them
/// in arrival order to a heap of `bound` (the first fill it, a later one
/// equal to or above the root is discarded, else it replaces the root);
/// later tuples go the same way. offerTopK is that heap with the caller's
/// plain comparator. Fewer tuples are sorted whole by pgSort instead.
/// Heapifies items (in arrival order) in place; returns the heap's size.
pub fn heapifyBounded(items: []u32, bound: usize, context: anytype) types.Error!usize {
    var used: usize = 0;
    for (0..items.len) |at| try offerTopK(items[0..bound], &used, items[at], context);
    return used;
}

/// sort_bounded_heap: pops the root (the largest) into the slot the heap
/// gives up at its end until one entry is left, so the kept tuples end up
/// ascending with ties in the heap's order.
pub fn popSortHeap(items: []u32, context: anytype) types.Error!void {
    var count = items.len;
    while (count > 1) {
        const top = items[0];
        count -= 1;
        // tuplesort_heap_delete_top: the last entry sifts down from the root.
        const moving = items[count];
        var hole: usize = 0;
        while (true) {
            var child = 2 * hole + 1;
            if (child >= count) break;
            if (child + 1 < count and try context.order(items[child + 1], items[child]) > 0) child += 1;
            if (try context.order(moving, items[child]) >= 0) break;
            items[hole] = items[child];
            hole = child;
        }
        items[hole] = moving;
        items[count] = top;
    }
}

/// PostgreSQL's in-memory sort (src/include/lib/sort_template.h, the qsort
/// tuplesort runs over its tuples): insertion sort below 7 items, a presorted
/// check, median-of-three (ninther above 40) pivots and Bentley-McIlroy
/// three-way partitioning. Not stable: equal keys leave in the order
/// PostgreSQL's Sort node gives them, which a query without a total order
/// shows. In place; comparison errors leave `items` permuted but complete.
pub fn pgSort(items: []u32, context: anytype) types.Error!void {
    // A strictly descending input (ORDER BY ... DESC over rows stored
    // ascending) holds no equal keys, so its sorted order is unique: the
    // reversal is exactly what the qsort returns, in n - 1 comparisons
    // instead of its worst pattern. Any other input pays one or two
    // comparisons before the qsort.
    if (items.len >= 2 and try context.order(items[0], items[1]) > 0) {
        var at: usize = 2;
        while (at < items.len and try context.order(items[at - 1], items[at]) > 0) at += 1;
        if (at == items.len) {
            var low: usize = 0;
            var high: usize = items.len - 1;
            while (low < high) : ({
                low += 1;
                high -= 1;
            }) swapItems(items, low, high);
            return;
        }
    }
    return qsort(items, context);
}

/// pgSort over items whose first sort key the caller abbreviated to keys[i]
/// for items[i] (PostgreSQL's abbreviated keys, datum1): an order-preserving
/// u64, so keys that differ decide a comparison exactly as the full
/// comparison would. Equal keys fall back to `full.compareFrom(a, b, first)`
/// from the first sort key, or from the second when `exact` (equal keys
/// then mean equal first keys). Every comparison returns the full
/// comparison's sign, so pgSort makes the same moves; it runs over
/// positions in the compact key array instead of the rows, which is what
/// saves the time. `full.checkpoint()` runs once per comparison, as the
/// full comparator's own does. `positions` holds items.len entries; the
/// keys' storage is reused afterwards. Errors leave `items` unchanged.
pub fn pgSortAbbreviated(items: []u32, keys: []u64, positions: []u32, full: anytype, exact: bool) types.Error!void {
    const n = items.len;
    for (positions[0..n], 0..) |*position, at| position.* = @intCast(at);
    const context: Abbreviated(@TypeOf(full)) = .{ .items = items, .keys = keys, .full = full, .first = @intFromBool(exact) };
    try pgSort(positions[0..n], &context);
    const held: [*]u32 = @ptrCast(keys.ptr);
    for (held[0..n], positions[0..n]) |*slot, position| slot.* = items[position];
    @memcpy(items, held[0..n]);
}

/// Inputs this short sort their rows directly.
pub const abbreviate_min = 16;

fn Abbreviated(comptime Full: type) type {
    return struct {
        items: []const u32,
        keys: []const u64,
        full: Full,
        first: usize,

        pub fn order(self: *const @This(), a: u32, b: u32) types.Error!i8 {
            try self.full.checkpoint();
            const x = self.keys[a];
            const y = self.keys[b];
            if (x != y) return if (x < y) -1 else 1;
            return try self.full.compareFrom(self.items[a], self.items[b], self.first);
        }
    };
}

/// Abbreviated key of a signed integer (ascending).
pub fn signedKey(value: i64) u64 {
    return @as(u64, @bitCast(value)) ^ (@as(u64, 1) << 63);
}

/// Abbreviated key of a float, consistent with NaN above everything,
/// NaN = NaN and -0 = 0 (ascending; exact).
pub fn floatKey(value: f64) u64 {
    if (value != value) return 0xfff8000000000000;
    const bits: u64 = @bitCast(if (value == 0) 0.0 else value);
    return if (bits >> 63 != 0) ~bits else bits | (@as(u64, 1) << 63);
}

/// The 8 bytes after `skip` (a prefix every compared value shares), big
/// endian and zero padded: an inexact key consistent with byte order.
pub fn bytesKey(bytes: []const u8, skip: usize) u64 {
    var word: u64 = 0;
    const rest = bytes[skip..];
    for (0..8) |at| word = (word << 8) | (if (at < rest.len) rest[at] else 0);
    return word;
}

/// sort_template.h's qsort itself (pgSort's body; recursion stays here).
fn qsort(items: []u32, context: anytype) types.Error!void {
    var a: usize = 0;
    var n: usize = items.len;
    while (true) {
        if (n < 7) {
            var pm = a + 1;
            while (pm < a + n) : (pm += 1) {
                var pl = pm;
                while (pl > a and try context.order(items[pl - 1], items[pl]) > 0) : (pl -= 1) swapItems(items, pl, pl - 1);
            }
            return;
        }
        presorted: {
            var pm = a + 1;
            while (pm < a + n) : (pm += 1) if (try context.order(items[pm - 1], items[pm]) > 0) break :presorted;
            return;
        }
        var pm = a + n / 2;
        if (n > 7) {
            var pl = a;
            var pn = a + n - 1;
            if (n > 40) {
                const d = n / 8;
                pl = try med3(items, pl, pl + d, pl + 2 * d, context);
                pm = try med3(items, pm - d, pm, pm + d, context);
                pn = try med3(items, pn - 2 * d, pn - d, pn, context);
            }
            pm = try med3(items, pl, pm, pn, context);
        }
        swapItems(items, a, pm);
        var pa = a + 1;
        var pb = pa;
        var pc = a + n - 1;
        var pd = pc;
        while (true) {
            while (pb <= pc) : (pb += 1) {
                const r = try context.order(items[pb], items[a]);
                if (r > 0) break;
                if (r == 0) {
                    swapItems(items, pa, pb);
                    pa += 1;
                }
            }
            while (pb <= pc) : (pc -= 1) {
                const r = try context.order(items[pc], items[a]);
                if (r < 0) break;
                if (r == 0) {
                    swapItems(items, pc, pd);
                    pd -= 1;
                }
            }
            if (pb > pc) break;
            swapItems(items, pb, pc);
            pb += 1;
            pc -= 1;
        }
        const pn = a + n;
        var d1 = @min(pa - a, pb - pa);
        swapRun(items, a, pb - d1, d1);
        d1 = @min(pd - pc, pn - pd - 1);
        swapRun(items, pb, pn - d1, d1);
        d1 = pb - pa;
        const d2 = pd - pc;
        if (d1 <= d2) {
            if (d1 > 1) try qsort(items[a..][0..d1], context);
            if (d2 <= 1) return;
            a = pn - d2;
            n = d2;
        } else {
            if (d2 > 1) try qsort(items[pn - d2 ..][0..d2], context);
            if (d1 <= 1) return;
            n = d1;
        }
    }
}

fn swapItems(items: []u32, x: usize, y: usize) void {
    const held = items[x];
    items[x] = items[y];
    items[y] = held;
}

fn swapRun(items: []u32, x: usize, y: usize, count: usize) void {
    for (0..count) |i| swapItems(items, x + i, y + i);
}

fn med3(items: []const u32, a: usize, b: usize, c: usize, context: anytype) types.Error!usize {
    return if (try context.order(items[a], items[b]) < 0)
        (if (try context.order(items[b], items[c]) < 0) b else if (try context.order(items[a], items[c]) < 0) c else a)
    else
        (if (try context.order(items[b], items[c]) > 0) b else if (try context.order(items[a], items[c]) < 0) a else c);
}

/// Sorts `items`; returns the number of comparisons made.
pub fn mergeSort(items: []u32, scratch: []u32, context: anytype) types.Error!u64 {
    if (scratch.len < items.len) return error.WorkspaceCapacity;
    var comparisons: u64 = 0;
    var source: []u32 = items;
    var target: []u32 = scratch[0..items.len];
    var in_scratch = false;
    var width: usize = 1;
    while (width < items.len) : (width *= 2) {
        var start: usize = 0;
        while (start < items.len) : (start += 2 * width) {
            const middle = @min(start + width, items.len);
            const end = @min(start + 2 * width, items.len);
            var i = start;
            var j = middle;
            var k = start;
            while (i < middle and j < end) : (k += 1) {
                comparisons += 1;
                // Strictly-less from the right keeps equal keys in order.
                if ((context.order(source[j], source[i]) catch |err| {
                    if (in_scratch) @memcpy(items, source);
                    return err;
                }) < 0) {
                    target[k] = source[j];
                    j += 1;
                } else {
                    target[k] = source[i];
                    i += 1;
                }
            }
            while (i < middle) : (k += 1) {
                target[k] = source[i];
                i += 1;
            }
            while (j < end) : (k += 1) {
                target[k] = source[j];
                j += 1;
            }
        }
        const swap = source;
        source = target;
        target = swap;
        in_scratch = !in_scratch;
    }
    if (in_scratch) @memcpy(items, source);
    return comparisons;
}
