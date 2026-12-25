//! ANALYZE's per-column statistics (Layer 0), after analyze.c of PostgreSQL
//! 18.7: compute_scalar_stats, compute_distinct_stats, compute_trivial_stats
//! and analyze_mcv_list, over a sample the caller gathered into its own
//! workspace. Nothing is allocated and nothing is stored: pg_statistic and
//! pg_stats compute the rows of an analyzed table when they are read, from
//! the rows the reading snapshot sees.
//!
//! The array, tsvector and range specific slots (array_typanalyze,
//! ts_typanalyze, range_typanalyze) are not computed; their scalar slots are.
const std = @import("std");
const types = @import("types.sig");

/// default_statistics_target.
pub const default_target = 100;
/// 300 rows per histogram bin (std_typanalyze).
pub const rows_per_bin = 300;
/// Values wider than this count as distinct and are not compared.
pub const width_threshold = 1024;

/// How the values of a type are compared (std_typanalyze's choice).
pub const Method = enum { scalar, distinct, trivial };

pub fn methodOf(ty: types.Type) Method {
    const element = types.elementType(ty) orelse ty;
    // No equality operator: only the null fraction and the width.
    if (element == .json or element == .xml or element == .jsonpath or element == .refcursor or
        element == .point or element == .box or element == .lseg or element == .line or element == .path or element == .polygon or element == .circle) return .trivial;
    // Equality (a hash class) without an order.
    if (element == .xid or element == .aclitem) return if (element == ty) .distinct else .trivial;
    return .scalar;
}

/// Selection sampling (Knuth's Algorithm S): `wanted` of `total` rows in
/// their stored order, every row equally likely, the same rows each time.
pub const Sampler = struct {
    total: u64,
    wanted: u64,
    seen: u64 = 0,
    chosen: u64 = 0,
    random: @import("pg_prng.sig").State = .{},

    pub fn init(total: u64, wanted: u64) Sampler {
        var out: Sampler = .{ .total = total, .wanted = @min(total, wanted) };
        out.random.seed(total);
        return out;
    }

    pub fn take(self: *Sampler) bool {
        const left = self.total -| self.seen;
        self.seen += 1;
        const need = self.wanted - self.chosen;
        if (need == 0 or left == 0) return false;
        if (need < left and self.random.double() * @as(f64, @floatFromInt(left)) >= @as(f64, @floatFromInt(need))) return false;
        self.chosen += 1;
        return true;
    }
};

/// A most common value: its first position in the sorted sample.
pub const Common = struct { count: u32, first: u32 };

pub fn Statistics(comptime config: types.Config) type {
    const V = types.Values(config);
    return struct {
        pub const Result = struct {
            null_frac: f32 = 0,
            width: i32 = 0,
            distinct: f32 = 0,
            correlation: ?f32 = null,
            /// Most common values, most frequent first (positions in `order`).
            common: []Common = &.{},
            /// Bins + 1 bounds, or none (sample positions, in order).
            histogram: []u32 = &.{},
        };

        /// The sample of one column: `values` its non-NULL, not too wide
        /// values in row order; the counts cover every sampled row.
        pub const Sample = struct {
            values: []const V.Cell,
            rows: u32,
            nulls: u32 = 0,
            too_wide: u32 = 0,
            total_width: f64 = 0,
            /// The rows of the whole table.
            total_rows: f64,
            /// typlen when positive (a fixed-width type).
            fixed_width: ?i32 = null,
        };

        /// Scratch: `order` as long as the sample, `common` and `histogram`
        /// target and target + 1 long.
        pub const Room = struct { order: []u32, common: []Common, histogram: []u32 };

        /// Null when nothing was sampled (no pg_statistic row).
        pub fn compute(sample: *const Sample, method: Method, target: usize, room: *const Room) ?Result {
            if (sample.rows == 0) return null;
            var out: Result = .{};
            const rows: f64 = @floatFromInt(sample.rows);
            const nonnull: f64 = rows - @as(f64, @floatFromInt(sample.nulls));
            out.null_frac = @floatCast(@as(f64, @floatFromInt(sample.nulls)) / rows);
            out.width = sample.fixed_width orelse if (nonnull > 0) @intFromFloat(sample.total_width / nonnull) else 0;
            if (nonnull == 0) return out;
            if (method == .trivial) return out;
            if (sample.values.len == 0) {
                // Every value too wide: assume they are all distinct.
                out.distinct = @floatCast(-1.0 * (1.0 - @as(f64, out.null_frac)));
                return out;
            }
            scalar(sample, method, target, room, &out);
            return out;
        }

        fn less(values: []const V.Cell, a: u32, b: u32) bool {
            const order = V.compare(&values[a], &values[b]);
            return if (order != 0) order < 0 else a < b;
        }

        /// Heapsort of sample positions by value, then position.
        fn sort(values: []const V.Cell, order: []u32) void {
            for (order, 0..) |*slot, index| slot.* = @intCast(index);
            var start = order.len / 2;
            while (start != 0) {
                start -= 1;
                sift(values, order, start, order.len);
            }
            var end = order.len;
            while (end > 1) {
                end -= 1;
                std.mem.swap(u32, &order[0], &order[end]);
                sift(values, order, 0, end);
            }
        }

        fn sift(values: []const V.Cell, order: []u32, from: usize, end: usize) void {
            var at = from;
            while (2 * at + 1 < end) {
                var child = 2 * at + 1;
                if (child + 1 < end and less(values, order[child], order[child + 1])) child += 1;
                if (!less(values, order[at], order[child])) return;
                std.mem.swap(u32, &order[at], &order[child]);
                at = child;
            }
        }

        /// compute_scalar_stats. A type without an order gets no histogram
        /// and no correlation (compute_distinct_stats; the sample is sorted
        /// by the engine's own total order, so its counts are exact).
        fn scalar(sample: *const Sample, method: Method, target: usize, room: *const Room, out: *Result) void {
            const values = sample.values;
            const order = room.order[0..values.len];
            sort(values, order);
            const track = room.common[0..target];
            var tracked: usize = 0;
            var xy_sum: f64 = 0;
            var distinct: u32 = 0;
            var multiple: u32 = 0;
            var run: u32 = 0;
            for (order, 0..) |position, index| {
                xy_sum += @as(f64, @floatFromInt(index)) * @as(f64, @floatFromInt(position));
                run += 1;
                if (index + 1 < order.len and V.compare(&values[position], &values[order[index + 1]]) == 0) continue;
                distinct += 1;
                if (run > 1) {
                    multiple += 1;
                    if (tracked < track.len or (tracked != 0 and run > track[tracked - 1].count)) {
                        if (tracked < track.len) tracked += 1;
                        var at = tracked - 1;
                        while (at > 0 and run > track[at - 1].count) : (at -= 1) track[at] = track[at - 1];
                        track[at] = .{ .count = run, .first = @intCast(index + 1 - run) };
                    }
                }
                run = 0;
            }
            const rows: f64 = @floatFromInt(sample.rows);
            const null_frac: f64 = out.null_frac;
            var estimate: f64 = undefined;
            if (multiple == 0) {
                estimate = -1.0 * (1.0 - null_frac);
            } else if (sample.too_wide == 0 and multiple == distinct) {
                estimate = @floatFromInt(distinct);
            } else {
                // Haas and Stokes' Duj1 estimator.
                const once: f64 = @floatFromInt(distinct - multiple + sample.too_wide);
                const seen = once + @as(f64, @floatFromInt(multiple));
                const n = rows - @as(f64, @floatFromInt(sample.nulls));
                const all = sample.total_rows * (1.0 - null_frac);
                estimate = if (all > 0) (n * seen) / ((n - once) + once * n / all) else 0;
                if (estimate < seen) estimate = seen;
                if (estimate > all) estimate = all;
                estimate = @floor(estimate + 0.5);
            }
            if (estimate > 0.1 * sample.total_rows) estimate = -(estimate / sample.total_rows);
            out.distinct = @floatCast(estimate);

            var common = tracked;
            if (!(tracked == distinct and sample.too_wide == 0 and estimate > 0) and common > 0)
                common = commonKept(track[0..common], @as(f64, out.distinct), null_frac, rows, sample.total_rows);
            out.common = track[0..common];
            if (method != .scalar) return;

            const bounds = if (distinct - common > target) target + 1 else distinct - common;
            if (bounds >= 2) histogram(order, out.common, room.histogram[0..bounds]);
            if (bounds >= 2) out.histogram = room.histogram[0..bounds];
            if (values.len > 1) {
                const n: f64 = @floatFromInt(values.len);
                const x_sum = (n - 1) * n / 2.0;
                const x2_sum = (n - 1) * n * (2 * n - 1) / 6.0;
                out.correlation = @floatCast((n * xy_sum - x_sum * x_sum) / (n * x2_sum - x_sum * x_sum));
            }
        }

        /// analyze_mcv_list: how many of the candidates are significantly
        /// more common than the average of the values left out.
        fn commonKept(track: []const Common, stored_distinct: f64, null_frac: f64, rows: f64, total: f64) usize {
            var kept = track.len;
            if (rows == total or total <= 1.0) return kept;
            const table_distinct = if (stored_distinct < 0) -stored_distinct * total else stored_distinct;
            var sum: f64 = 0;
            for (track[0 .. kept - 1]) |entry| sum += @floatFromInt(entry.count);
            while (kept > 0) {
                var selectivity = std.math.clamp(1.0 - sum / rows - null_frac, 0.0, 1.0);
                const others = table_distinct - @as(f64, @floatFromInt(kept - 1));
                if (others > 1) selectivity /= others;
                const count: f64 = @floatFromInt(track[kept - 1].count);
                const k = total * count / rows;
                const variance = rows * k * (total - k) * (total - rows) / (total * total * (total - 1));
                if (count > selectivity * rows + 2 * @sqrt(variance) + 0.5) break;
                kept -= 1;
                if (kept == 0) break;
                sum -= @floatFromInt(track[kept - 1].count);
            }
            return kept;
        }

        /// Equal-count bounds over the sorted values without the most
        /// common ones.
        fn histogram(order: []const u32, common: []const Common, bounds: []u32) void {
            var left = order.len;
            for (common) |entry| left -= entry.count;
            const bins = bounds.len - 1;
            const delta = (left - 1) / bins;
            const fraction = (left - 1) % bins;
            var at: usize = 0;
            var part: usize = 0;
            for (bounds) |*bound| {
                bound.* = order[skipCommon(common, at)];
                at += delta;
                part += fraction;
                if (part >= bins) {
                    at += 1;
                    part -= bins;
                }
            }
        }

        /// The sorted position of the `rank`-th value that is not common.
        fn skipCommon(common: []const Common, rank: usize) usize {
            var at = rank;
            // Each pass moves past every run that starts at or before `at`
            // and was not counted yet; runs are disjoint, so summing the
            // runs that begin at or before the answer converges upward.
            while (true) {
                var skipped: usize = 0;
                for (common) |entry| {
                    if (entry.first <= at) skipped += entry.count;
                }
                if (rank + skipped == at) return at;
                at = rank + skipped;
            }
        }
    };
}

test "histogram and most common values of a full sample" {
    const V = types.Values(.{});
    const S = Statistics(.{});
    var values: [8]V.Cell = undefined;
    for (&values, [_]i64{ 5, 1, 9, 5, 7, 5, 3, 9 }) |*cell, value| cell.* = .{ .integer = value };
    var order: [8]u32 = undefined;
    var common: [100]Common = undefined;
    var histogram: [101]u32 = undefined;
    const sample: S.Sample = .{ .values = &values, .rows = 8, .total_rows = 8, .fixed_width = 4 };
    const result = S.compute(&sample, .scalar, 100, &.{ .order = &order, .common = &common, .histogram = &histogram }).?;
    try std.testing.expectEqual(@as(usize, 2), result.common.len);
    try std.testing.expectEqual(@as(i64, 5), values[order[result.common[0].first]].integer);
    try std.testing.expectEqual(@as(i64, 9), values[order[result.common[1].first]].integer);
    try std.testing.expectEqual(@as(usize, 3), result.histogram.len);
    for (result.histogram, [_]i64{ 1, 3, 7 }) |bound, value| try std.testing.expectEqual(value, values[bound].integer);
}
