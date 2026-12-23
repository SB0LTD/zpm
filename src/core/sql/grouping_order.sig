//! The order PostgreSQL's sorted grouping-sets strategy emits its groups in
//! (planner.c preprocess_grouping_sets): expand_grouping_sets sorts the sets
//! by size (list_sort, PostgreSQL's qsort), extract_rollup_sets splits them
//! into the fewest chains of nested sets (Hopcroft-Karp,
//! lib/bipartite_match.c), and reorder_grouping_sets gives each chain its
//! sort keys (following ORDER BY when there is one chain). A GroupAggregate
//! runs the chains one after another; within a chain the input is sorted by
//! the chain's keys (ASC NULLS LAST) and a group is emitted when its keys
//! change, finer sets before the coarser ones they roll into. Fixed
//! capacity, no allocation; more sets than `capacity` keep the caller's order.

const types = @import("types.sig");
const sort_module = @import("sort.sig");

pub const capacity = 64;
const infinity: i16 = 0x7fff;

pub const Order = struct {
    /// Per grouping set (the plan's list order): its chain and its place
    /// in the chain (0 = the largest set, which the chain is sorted by).
    chain: [capacity]u8 = undefined,
    rank: [capacity]u8 = undefined,
    /// Per chain: the group keys (indexes) in sort order.
    keys: [capacity][64]u8 = undefined,
    key_count: [capacity]u8 = undefined,
};

const BySize = struct {
    masks: []const u64,
    pub fn order(self: *const BySize, a: u32, b: u32) types.Error!i8 {
        const x = @popCount(self.masks[a]);
        const y = @popCount(self.masks[b]);
        return if (x < y) -1 else if (x > y) 1 else 0;
    }
};

const Match = struct {
    count: usize,
    masks: *const [capacity + 1]u64,
    limit: *const [capacity + 1]u8,
    pair_uv: [capacity + 1]u8 = @splat(0),
    pair_vu: [capacity + 1]u8 = @splat(0),
    distance: [capacity + 1]i16 = undefined,

    /// Set k is adjacent to set u when it is a strict subset of a smaller
    /// size (k < limit[u]); visited in ascending k, as PostgreSQL's
    /// adjacency arrays are walked.
    fn adjacent(self: *const Match, u: usize, k: usize) bool {
        return k < self.limit[u] and self.masks[k] & ~self.masks[u] == 0;
    }

    fn breadth(self: *Match) bool {
        var queue: [capacity + 2]u8 = undefined;
        var head: usize = 0;
        var tail: usize = 0;
        self.distance[0] = infinity;
        for (1..self.count + 1) |u| {
            if (self.pair_uv[u] == 0) {
                self.distance[u] = 0;
                queue[head] = @intCast(u);
                head += 1;
            } else self.distance[u] = infinity;
        }
        while (tail < head) {
            const u = queue[tail];
            tail += 1;
            if (self.distance[u] < self.distance[0]) {
                for (1..self.count + 1) |k| {
                    if (!self.adjacent(u, k)) continue;
                    const next = self.pair_vu[k];
                    if (self.distance[next] == infinity) {
                        self.distance[next] = 1 + self.distance[u];
                        queue[head] = next;
                        head += 1;
                    }
                }
            }
        }
        return self.distance[0] != infinity;
    }

    fn depth(self: *Match, u: usize) bool {
        if (u == 0) return true;
        if (self.distance[u] == infinity) return false;
        const next = self.distance[u] + 1;
        for (1..self.count + 1) |k| {
            if (!self.adjacent(u, k)) continue;
            if (self.distance[self.pair_vu[k]] == next) {
                if (self.depth(self.pair_vu[k])) {
                    self.pair_vu[k] = @intCast(u);
                    self.pair_uv[u] = @intCast(k);
                    return true;
                }
            }
        }
        self.distance[u] = infinity;
        return false;
    }
};

/// Fills `out` for the grouping sets `masks` (bit i: group key i), in the
/// plan's list order; `sort_keys` are the ORDER BY items as group key
/// indexes (0xff: not a group key). False when there are too many sets.
pub fn plan(masks: []const u64, sort_keys: []const u8, out: *Order) types.Error!bool {
    const n = masks.len;
    if (n == 0 or n > capacity) return false;
    var sorted: [capacity]u32 = undefined;
    for (0..n) |index| sorted[index] = @intCast(index);
    const by_size: BySize = .{ .masks = masks };
    try sort_module.pgSort(sorted[0..n], &by_size);
    var first: usize = 0;
    while (first < n and masks[sorted[first]] == 0) first += 1;
    // Distinct non-empty sets, indexed from 1 (extract_rollup_sets).
    var unique: [capacity + 1]u64 = undefined;
    var limit: [capacity + 1]u8 = undefined;
    var unique_of: [capacity]u8 = @splat(0);
    var next: usize = 1;
    var same_size_from: usize = 0;
    var size: usize = 0;
    for (sorted[first..n]) |set| {
        const candidate = masks[set];
        const length: usize = @popCount(candidate);
        var duplicate: usize = 0;
        if (size == length) {
            for (same_size_from..next) |k| if (unique[k] == candidate) {
                duplicate = k;
                break;
            };
        } else if (size < length) {
            size = length;
            same_size_from = next;
        }
        if (duplicate != 0) {
            unique_of[set] = @intCast(duplicate);
        } else {
            unique[next] = candidate;
            limit[next] = @intCast(same_size_from);
            unique_of[set] = @intCast(next);
            next += 1;
        }
    }
    const count = next - 1;
    var match: Match = .{ .count = count, .masks = &unique, .limit = &limit };
    while (match.breadth()) {
        for (1..count + 1) |u| {
            if (match.pair_uv[u] == 0) _ = match.depth(u);
        }
    }
    var chain_of: [capacity + 1]u8 = @splat(0);
    var chains: usize = 0;
    for (1..count + 1) |i| {
        const u = match.pair_vu[i];
        const v = match.pair_uv[i];
        if (u > 0 and u < i) {
            chain_of[i] = chain_of[u];
        } else if (v > 0 and v < i) {
            chain_of[i] = chain_of[v];
        } else {
            chains += 1;
            chain_of[i] = @intCast(chains);
        }
    }
    if (chains == 0) chains = 1; // only empty sets
    // Each chain's sets, smallest first: the empty sets head the first
    // chain, then every distinct set's copies in unique order.
    for (0..chains) |c| {
        var members: [capacity]u8 = undefined;
        var length: usize = 0;
        if (c == 0) for (sorted[0..first]) |set| {
            members[length] = @intCast(set);
            length += 1;
        };
        for (1..count + 1) |i| {
            if (chain_of[i] != c + 1) continue;
            for (sorted[first..n]) |set| if (unique_of[set] == i) {
                members[length] = @intCast(set);
                length += 1;
            };
        }
        // reorder_grouping_sets: the keys in prefix order.
        var keys: [64]u8 = undefined;
        var key_total: usize = 0;
        var follow = chains == 1 and sort_keys.len != 0;
        for (members[0..length], 0..) |set, position| {
            var fresh = masks[set];
            for (keys[0..key_total]) |key| fresh &= ~(@as(u64, 1) << @intCast(key));
            while (follow and sort_keys.len > key_total and fresh != 0) {
                const key = sort_keys[key_total];
                if (key < 64 and (fresh >> @intCast(key)) & 1 != 0) {
                    keys[key_total] = key;
                    key_total += 1;
                    fresh &= ~(@as(u64, 1) << @intCast(key));
                } else {
                    follow = false;
                    break;
                }
            }
            while (fresh != 0) {
                const key: u8 = @intCast(@ctz(fresh));
                keys[key_total] = key;
                key_total += 1;
                fresh &= fresh - 1;
            }
            out.chain[set] = @intCast(c);
            out.rank[set] = @intCast(length - 1 - position);
        }
        out.keys[c] = keys;
        out.key_count[c] = @intCast(key_total);
    }
    return true;
}
