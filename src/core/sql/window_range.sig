//! RANGE frames with offset PRECEDING / FOLLOWING over non-integer sort
//! keys (query lane): PostgreSQL's in_range support functions
//! (in_range_float8_float8, in_range_numeric_numeric,
//! in_range_{date,timestamp,timestamptz,time,timetz,interval}_interval).
//!
//! `test(val, base, offset, sub, less)` answers whether `val` lies on the
//! `less` side of `base -/+ offset` (`val <= sum` when less, `val >= sum`
//! otherwise; sub selects subtraction), with PostgreSQL's treatment of
//! NaN (above everything), infinities (every value infinitely precedes
//! +Infinity and follows -Infinity) and overflow. A frame bound is the
//! first row of the sorted partition where the test (or its negation)
//! turns true, so the executor can search for it.

const std = @import("std");
const types = @import("types.sig");
const temporal = @import("temporal.sig");
const numeric = @import("numeric.sig");
const value_module = @import("value.sig");

const Error = types.Error;

pub fn InRange(comptime V: type, comptime Io: type) type {
    return struct {
        /// The offset's own check (PostgreSQL raises it on the first row
        /// the frame is computed for): negative, NaN or -Infinity sizes
        /// are 22013.
        pub fn validOffset(offset: *const V.Cell) bool {
            return switch (offset.*) {
                .integer => |value| value >= 0,
                .float8 => |value| !std.math.isNan(value) and value >= 0,
                .float4 => |value| !std.math.isNan(value) and value >= 0,
                .numeric => |*value| switch (value.special) {
                    .nan, .ninf => false,
                    .pinf => true,
                    .finite => !value.negative or numericZero(value),
                },
                .interval => true,
                else => true,
            };
        }

        fn numericZero(value: *const numeric.Numeric) bool {
            const zero: numeric.Numeric = .{};
            return numeric.compareValues(value, &zero) == 0;
        }

        /// interval_sign(offset) < 0, or for time keys a negative time
        /// part (time_pl_interval ignores months and days).
        fn negativeInterval(key: *const V.Cell, offset: temporal.Interval) bool {
            return switch (key.*) {
                .time, .timetz => offset.us < 0,
                else => temporal.compareInterval(offset, .{}) < 0,
            };
        }

        pub fn holds(val: *const V.Cell, base: *const V.Cell, offset: *const V.Cell, sub: bool, less: bool, session: *const value_module.Session) Error!bool {
            switch (base.*) {
                .float8, .float4 => {
                    const o: f64 = switch (offset.*) {
                        .float8 => |x| x,
                        .float4 => |x| x,
                        .integer => |x| @floatFromInt(x),
                        else => return error.TypeMismatch,
                    };
                    if (std.math.isNan(o) or o < 0) return error.InvalidWindowFrameOffset;
                    const v = floatOf(val);
                    const b = floatOf(base);
                    if (std.math.isNan(v)) return if (std.math.isNan(b)) true else !less;
                    if (std.math.isNan(b)) return less;
                    if (std.math.isInf(o) and std.math.isInf(b) and (if (sub) b > 0 else b < 0)) return true;
                    const sum = if (sub) b - o else b + o;
                    return if (less) v <= sum else v >= sum;
                },
                .numeric => |*b| {
                    if (offset.* != .numeric) return error.TypeMismatch;
                    const o = &offset.numeric;
                    if (!validOffset(offset)) return error.InvalidWindowFrameOffset;
                    const v = &val.numeric;
                    if (v.special == .nan) return if (b.special == .nan) true else !less;
                    if (b.special == .nan) return less;
                    var sum: numeric.Numeric = undefined;
                    if (o.special == .pinf) {
                        // base +/- Infinity: the infinity of that sign, unless
                        // base is the opposite infinity (then every row).
                        if (if (sub) b.special == .pinf else b.special == .ninf) return true;
                        sum = .{ .special = if (sub) .ninf else .pinf };
                    } else {
                        const result = try Io.arithmetic(if (sub) .sub else .add, base, offset, .numeric, session);
                        sum = result.numeric;
                    }
                    const order = numeric.compareValues(v, &sum);
                    return if (less) order <= 0 else order >= 0;
                },
                .interval => |b| {
                    if (offset.* != .interval) return error.TypeMismatch;
                    const o = offset.interval;
                    if (negativeInterval(base, o)) return error.InvalidWindowFrameOffset;
                    if (temporal.intervalNoEnd(o) and (if (sub) temporal.intervalNoEnd(b) else temporal.intervalNoBegin(b))) return true;
                    const sum = try temporal.addIntervals(b, if (sub) try temporal.negateInterval(o) else o);
                    const order = temporal.compareInterval(val.interval, sum);
                    return if (less) order <= 0 else order >= 0;
                },
                .date, .timestamp, .timestamptz => {
                    if (offset.* != .interval) return error.TypeMismatch;
                    const o = offset.interval;
                    if (negativeInterval(base, o)) return error.InvalidWindowFrameOffset;
                    const b = stampOf(base);
                    const v = stampOf(val);
                    if (temporal.intervalNoEnd(o) and (if (sub) b == temporal.timestamp_no_end else b == temporal.timestamp_no_begin)) return true;
                    const span = if (sub) try temporal.negateInterval(o) else o;
                    const sum = if (base.* == .timestamptz) try temporal.timestamptzPlus(b, span, &session.zone) else try temporal.timestampPlus(b, span);
                    return if (less) v <= sum else v >= sum;
                },
                .time => |b| {
                    if (offset.* != .interval) return error.TypeMismatch;
                    const o = offset.interval;
                    if (negativeInterval(base, o)) return error.InvalidWindowFrameOffset;
                    var sum: i64 = undefined;
                    if (sub) sum = b - o.us else {
                        const added = @addWithOverflow(b, o.us);
                        if (added[1] != 0) return less;
                        sum = added[0];
                    }
                    return if (less) val.time <= sum else val.time >= sum;
                },
                .timetz => |b| {
                    if (offset.* != .interval) return error.TypeMismatch;
                    const o = offset.interval;
                    if (negativeInterval(base, o)) return error.InvalidWindowFrameOffset;
                    var sum = b;
                    if (sub) sum.us = b.us - o.us else {
                        const added = @addWithOverflow(b.us, o.us);
                        if (added[1] != 0) return less;
                        sum.us = added[0];
                    }
                    const order = timetzOrder(val.timetz, sum);
                    return if (less) order <= 0 else order >= 0;
                },
                else => return error.UnsupportedStatement,
            }
        }

        fn floatOf(cell: *const V.Cell) f64 {
            return switch (cell.*) {
                .float8 => |x| x,
                .float4 => |x| x,
                .integer => |x| @floatFromInt(x),
                else => std.math.nan(f64),
            };
        }

        /// A date or timestamp as a timestamp (date2timestamp; infinities kept).
        fn stampOf(cell: *const V.Cell) i64 {
            return switch (cell.*) {
                .timestamp, .timestamptz => |us| us,
                .date => |days| if (days == temporal.date_no_begin) temporal.timestamp_no_begin else if (days == temporal.date_no_end) temporal.timestamp_no_end else @as(i64, days) * temporal.usecs_per_day,
                else => 0,
            };
        }

        /// timetz_cmp_internal: by UTC instant, then by zone.
        fn timetzOrder(a: anytype, b: @TypeOf(a)) i8 {
            const t1: i128 = @as(i128, a.us) + @as(i128, a.zone) * 1000000;
            const t2: i128 = @as(i128, b.us) + @as(i128, b.zone) * 1000000;
            if (t1 != t2) return if (t1 < t2) -1 else 1;
            if (a.zone != b.zone) return if (a.zone < b.zone) -1 else 1;
            return 0;
        }
    };
}
