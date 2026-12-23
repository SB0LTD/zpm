//! Sequences (Layer 0, design §4.11, §4.6): CREATE SEQUENCE option
//! resolution, PostgreSQL's nextval/setval arithmetic with SEQ_LOG_VALS
//! log-ahead, per-session currval/lastval state and a small slot bitset.
//!
//! Sequence values are non-transactional: nextval and setval change the slot
//! at once and are never rolled back. Durability follows PostgreSQL's WAL
//! ordering: a nextval that exhausts log_cnt logs last_value + 32 increments
//! (`logged`), which rides on the current transaction's change record; an
//! aborted transaction's logged value is carried into the next durable
//! append by the Database. CACHE n > 1 preallocates n values per session as
//! PostgreSQL does (nextCached): the session hands them out without touching
//! the shared state; values cached by a session that never uses them are gaps.
const types = @import("types.sig");
const exclusive = @import("exclusive.sig");
const messages = @import("messages.sig");
const Error = types.Error;

/// PostgreSQL SEQ_LOG_VALS.
pub const log_values: i64 = 32;

/// A table column dependency. Table OID zero detaches the sequence.
pub const Ownership = struct { table: u32 = 0, column: u16 = 0 };

/// Parsed CREATE SEQUENCE / identity options (null: not given).
pub const Options = struct {
    /// Parser-observed conflicting/redundant options; defer semantic failure
    /// until resolution so an existing conditional target can be skipped.
    duplicate_options: bool = false,
    increment: ?i64 = null,
    min: ?i64 = null,
    max: ?i64 = null,
    no_min: bool = false,
    no_max: bool = false,
    start: ?i64 = null,
    cache: ?i64 = null,
    cycle: bool = false,
    /// CYCLE or NO CYCLE was written (ALTER SEQUENCE keeps it otherwise).
    cycle_set: bool = false,
    /// AS smallint|integer|bigint (type OID 21/23/20); 0 = bigint.
    type_oid: u32 = 0,
    /// AS name, a bare word that is no built-in type: its source offset
    /// and length (CREATE SEQUENCE reports it when no type has the name).
    unknown_type_at: u32 = 0,
    unknown_type_len: u16 = 0,
    /// ALTER SEQUENCE RESTART [[WITH] value] (null value: the start value).
    restart: bool = false,
    restart_value: ?i64 = null,
    /// CREATE UNLOGGED SEQUENCE / ALTER SEQUENCE SET [UN]LOGGED: 'u' or
    /// 'p' (0: not written).
    persistence: u8 = 0,
};

/// Resolved sequence parameters.
pub const Spec = struct {
    type_oid: u32 = 20,
    increment: i64 = 1,
    min: i64 = 1,
    max: i64 = 0x7fffffffffffffff,
    start: i64 = 1,
    cycle: bool = false,
    /// Values a session preallocates per fetch (CACHE; PostgreSQL seqcache).
    cache: i64 = 1,
    /// relpersistence set on the sequence itself ('u' / 'p'; 0: an owned
    /// sequence follows its table, a standalone one is logged).
    persistence: u8 = 0,
};

fn typeBounds(oid: u32) Error![2]i64 {
    return switch (oid) {
        21 => .{ -32768, 32767 },
        23 => .{ -2147483648, 2147483647 },
        0, 20 => .{ -0x7fffffffffffffff - 1, 0x7fffffffffffffff },
        else => error.InvalidParameterValue,
    };
}

fn typeLabel(oid: u32) []const u8 {
    return switch (oid) {
        21 => "smallint",
        23 => "integer",
        else => "bigint",
    };
}

/// PostgreSQL's init_params messages (22023), written into `report`.
const Describe = struct {
    report: ?*messages.Report,
    identity: bool = false,

    fn fail(self: Describe, comptime format: []const u8, args: anytype) Error {
        const report = self.report orelse return error.InvalidParameterValue;
        return report.begin(error.InvalidParameterValue).message(format, args).raise();
    }

    fn bounds(self: Describe, oid: u32) Error![2]i64 {
        return typeBounds(oid) catch if (self.identity)
            self.fail("identity column type must be smallint, integer, or bigint", .{})
        else
            self.fail("sequence type must be smallint, integer, or bigint", .{});
    }

    /// The range checks shared by CREATE and ALTER (init_params order).
    fn check(self: Describe, out: *const Spec, limits: [2]i64, restart: ?i64) Error!void {
        if (out.max < limits[0] or out.max > limits[1]) return self.fail("MAXVALUE ({d}) is out of range for sequence data type {s}", .{ out.max, typeLabel(out.type_oid) });
        if (out.min < limits[0] or out.min > limits[1]) return self.fail("MINVALUE ({d}) is out of range for sequence data type {s}", .{ out.min, typeLabel(out.type_oid) });
        if (out.min >= out.max) return self.fail("MINVALUE ({d}) must be less than MAXVALUE ({d})", .{ out.min, out.max });
        if (out.start < out.min) return self.fail("START value ({d}) cannot be less than MINVALUE ({d})", .{ out.start, out.min });
        if (out.start > out.max) return self.fail("START value ({d}) cannot be greater than MAXVALUE ({d})", .{ out.start, out.max });
        if (restart) |value| {
            if (value < out.min) return self.fail("RESTART value ({d}) cannot be less than MINVALUE ({d})", .{ value, out.min });
            if (value > out.max) return self.fail("RESTART value ({d}) cannot be greater than MAXVALUE ({d})", .{ value, out.max });
        }
    }
};

/// PostgreSQL init_params: defaults by direction and type, then checks
/// (22023 for a zero increment, CACHE below 1, MINVALUE >= MAXVALUE, START
/// out of range or a bound outside the type). RESTART belongs to ALTER.
pub fn resolve(options: Options) Error!Spec {
    return resolveDescribed(options, null, false);
}

/// `resolve` describing a failure in `report` with PostgreSQL's message
/// (`identity`: the options of an identity column).
pub fn resolveDescribed(options: Options, report: ?*messages.Report, identity: bool) Error!Spec {
    if (options.duplicate_options) return error.Syntax;
    if (options.restart) return error.UnsupportedStatement;
    const describe: Describe = .{ .report = report, .identity = identity };
    const oid: u32 = if (options.type_oid == 0) 20 else options.type_oid;
    const bounds = try describe.bounds(oid);
    var out: Spec = .{ .type_oid = oid, .cycle = options.cycle, .persistence = options.persistence };
    out.increment = options.increment orelse 1;
    if (out.increment == 0) return describe.fail("INCREMENT must not be zero", .{});
    const ascending = out.increment > 0;
    out.max = if (options.max) |value| value else if (ascending) bounds[1] else -1;
    out.min = if (options.min) |value| value else if (ascending) 1 else bounds[0];
    out.start = options.start orelse if (ascending) out.min else out.max;
    try describe.check(&out, bounds, null);
    if (options.cache) |cache| {
        if (cache < 1) return describe.fail("CACHE ({d}) must be greater than zero", .{cache});
        out.cache = cache;
    }
    return out;
}

/// ALTER SEQUENCE: init_params with isInit false. Unwritten options keep
/// their values; a new AS type moves bounds that sat at the old type's
/// limits; NO MINVALUE / NO MAXVALUE take the defaults for the direction.
/// Returns the new spec and the RESTART value, if any. The current value
/// (or the RESTART value) must lie within the new bounds (22023).
pub const Altered = struct { spec: Spec, restart: ?i64 };

pub fn alter(current: Spec, last_value: i64, options: Options) Error!Altered {
    return alterDescribed(current, last_value, options, null, false);
}

pub fn alterDescribed(current: Spec, last_value: i64, options: Options, report: ?*messages.Report, identity: bool) Error!Altered {
    if (options.duplicate_options) return error.Syntax;
    const describe: Describe = .{ .report = report, .identity = identity };
    var out = current;
    if (options.type_oid != 0) {
        const old_bounds = try typeBounds(current.type_oid);
        const new_bounds = try describe.bounds(options.type_oid);
        out.type_oid = options.type_oid;
        if (current.max == old_bounds[1]) out.max = new_bounds[1];
        if (current.min == old_bounds[0]) out.min = new_bounds[0];
    }
    const bounds = try typeBounds(out.type_oid);
    if (options.increment) |increment| out.increment = increment;
    if (out.increment == 0) return describe.fail("INCREMENT must not be zero", .{});
    const ascending = out.increment > 0;
    if (options.max) |value| out.max = value else if (options.no_max) out.max = if (ascending) bounds[1] else -1;
    if (options.min) |value| out.min = value else if (options.no_min) out.min = if (ascending) 1 else bounds[0];
    if (options.start) |value| out.start = value;
    if (options.cycle_set) out.cycle = options.cycle;
    if (options.persistence != 0) out.persistence = options.persistence;
    const restart: ?i64 = if (options.restart) options.restart_value orelse out.start else null;
    try describe.check(&out, bounds, restart);
    if (options.cache) |cache| {
        if (cache < 1) return describe.fail("CACHE ({d}) must be greater than zero", .{cache});
        out.cache = cache;
    }
    // The current value must also lie within the new bounds (PostgreSQL
    // checks last_value against them only through RESTART / START).
    const value = restart orelse last_value;
    if (value < out.min) return describe.fail("RESTART value ({d}) cannot be less than MINVALUE ({d})", .{ value, out.min });
    if (value > out.max) return describe.fail("RESTART value ({d}) cannot be greater than MAXVALUE ({d})", .{ value, out.max });
    return .{ .spec = out, .restart = restart };
}

pub fn Sequences(comptime config: types.Config) type {
    const V = types.Values(config);
    return struct {
        pub const capacity = config.sequences;

        pub const Seq = struct {
            live: bool = false,
            pending_create: bool = false,
            pending_drop: bool = false,
            /// Transaction slot that created it (while pending_create).
            creator: u16 = 0,
            dead_csn: u64 = 0,
            oid: u32 = 0,
            namespace: u32 = 2200,
            name: V.Name = .{},
            spec: Spec = .{},
            last_value: i64 = 1,
            is_called: bool = false,
            log_cnt: i64 = 0,
            /// Value and flag a change record carries (newest wins).
            logged_value: i64 = 1,
            logged_called: bool = false,
            /// Identity owner: table OID (0 none) and column index.
            owner: u32 = 0,
            owner_column: types.ColumnNumber(config) = 0,
        };

        pub fn init(seq: *Seq, oid: u32, name: V.Name, spec: Spec, owner: u32, owner_column: types.ColumnNumber(config)) void {
            seq.* = .{ .live = true, .oid = oid, .name = name, .spec = spec, .last_value = spec.start, .logged_value = spec.start, .owner = owner, .owner_column = owner_column };
        }

        /// PostgreSQL nextval_internal with CACHE 1: returns the value and
        /// whether a new log-ahead value was recorded (seq.logged_*).
        pub fn next(seq: *Seq) Error!struct { value: i64, logged: bool } {
            const batch = try fetch(seq, 1);
            return .{ .value = batch.value, .logged = batch.logged };
        }

        pub const Batch = struct { value: i64, last: i64, logged: bool };

        /// PostgreSQL nextval_internal for CACHE > 1: fetches up to `cache`
        /// values (fewer at a bound without CYCLE), returns the first and the
        /// last fetched; the caller's session hands out the rest. Logs
        /// SEQ_LOG_VALS beyond them when the logged range is used up.
        pub fn nextCached(seq: *Seq) Error!Batch {
            return fetch(seq, seq.spec.cache);
        }

        /// The number of whole increments from `value` that stay within the
        /// sequence's bounds (nextval_internal's MAXVALUE / MINVALUE test).
        fn stepsToBound(value: i128, spec: Spec) i128 {
            if (spec.increment > 0) return @divTrunc(@as(i128, spec.max) - value, spec.increment);
            return @divTrunc(value - @as(i128, spec.min), -@as(i128, spec.increment));
        }

        /// nextval_internal (sequence.c) in closed form (B12 wave 7, RB-04):
        /// PostgreSQL's loop takes up to `cache` (+ SEQ_LOG_VALS) steps one
        /// at a time, which with a huge CACHE neither ends nor fits int64.
        /// The loop only ever wraps (CYCLE) on its first step, so its result
        /// is one optional wrap followed by a run of plain increments up to
        /// the bound; that run is computed with 128-bit arithmetic. Every
        /// value returned and stored lies within the sequence's bounds.
        fn fetch(seq: *Seq, cache: i64) Error!Batch {
            exclusive.require();
            const spec = seq.spec;
            const increment: i128 = spec.increment;
            var position: i128 = seq.last_value;
            var result: i128 = position;
            var last: i128 = position;
            var produced: i128 = 0;
            var count: i128 = cache;
            var log: i128 = seq.log_cnt;
            var logit = false;
            if (!seq.is_called) {
                produced += 1;
                count -= 1;
            }
            if (log < count or !seq.is_called) {
                count += log_values;
                log = count;
                logit = true;
            }
            if (count > 0 and produced == 0 and stepsToBound(position, spec) <= 0) {
                // The first step crosses the bound: 2200H, or CYCLE wraps.
                if (!spec.cycle) return error.SequenceLimit;
                position = if (spec.increment > 0) spec.min else spec.max;
                count -= 1;
                log -= 1;
                produced = 1;
                result = position;
                last = position;
            }
            const steps = @max(@min(count, stepsToBound(position, spec)), 0);
            const fresh = @min(steps, @as(i128, cache) - produced);
            if (fresh > 0) {
                if (produced == 0) result = position + increment;
                last = position + fresh * increment;
                log -= fresh;
                produced += fresh;
            }
            position += steps * increment;
            // Steps not taken (the bound stopped the run) are not logged.
            log -= count - steps;
            if (logit) {
                seq.logged_value = @intCast(position);
                seq.logged_called = true;
            }
            seq.last_value = @intCast(last);
            seq.is_called = true;
            seq.log_cnt = @intCast(@max(log, 0));
            return .{ .value = @intCast(result), .last = @intCast(last), .logged = logit };
        }

        /// setval: bounds are checked (22003); always logged.
        pub fn set(seq: *Seq, value: i64, called: bool) Error!void {
            // Detached readers read last_value and is_called together.
            exclusive.require();
            if (value < seq.spec.min or value > seq.spec.max) return error.NumericValueOutOfRange;
            seq.last_value = value;
            seq.is_called = called;
            seq.log_cnt = 0;
            seq.logged_value = value;
            seq.logged_called = called;
        }

        /// Replay of a sequence op.
        pub fn restore(seq: *Seq, value: i64, called: bool) void {
            // Detached readers read last_value and is_called together.
            exclusive.require();
            seq.last_value = value;
            seq.is_called = called;
            seq.log_cnt = 0;
            seq.logged_value = value;
            seq.logged_called = called;
        }

        /// Per-session currval/lastval state (design §4.11) and, for CACHE >
        /// 1, the session's preallocated values: values[i] is the last value
        /// returned and cached[i] the last value fetched (PostgreSQL elm->last
        /// and elm->cached); they differ while cached values remain.
        pub const Session = struct {
            oids: [capacity]u32 = @splat(0),
            values: [capacity]i64 = @splat(0),
            cached: [capacity]i64 = @splat(0),
            increments: [capacity]i64 = @splat(0),
            last: u32 = 0,

            fn find(self: *const Session, oid: u32) ?usize {
                if (oid == 0) return null;
                for (self.oids, 0..) |entry, index| if (entry == oid) return index;
                return null;
            }

            /// The next preallocated value of `oid`, if any (no shared state).
            pub fn cachedNext(self: *Session, oid: u32) ?i64 {
                const index = self.find(oid) orelse return null;
                if (self.values[index] == self.cached[index]) return null;
                self.values[index] += self.increments[index];
                self.last = oid;
                return self.values[index];
            }

            /// Records a fetched batch: `value` returned, values up to `last`
            /// preallocated with step `increment`.
            pub fn recordBatch(self: *Session, oid: u32, value: i64, last: i64, increment: i64, live: anytype) void {
                self.record(oid, value, live);
                const index = self.find(oid) orelse return;
                self.cached[index] = last;
                self.increments[index] = increment;
            }

            /// Forgets preallocated values (setval, ALTER SEQUENCE).
            pub fn forget(self: *Session, oid: u32) void {
                const index = self.find(oid) orelse return;
                self.cached[index] = self.values[index];
            }

            pub fn currval(self: *const Session, oid: u32) ?i64 {
                for (self.oids, self.values) |entry, value| if (entry == oid and oid != 0) return value;
                return null;
            }

            /// Records a nextval; `live` reports whether an OID still exists
            /// (entries of dropped sequences are reused when full).
            pub fn record(self: *Session, oid: u32, value: i64, live: anytype) void {
                self.last = oid;
                var free: ?usize = null;
                for (&self.oids, 0..) |entry, index| {
                    if (entry == oid) {
                        self.values[index] = value;
                        self.cached[index] = value;
                        return;
                    }
                    if (free == null and (entry == 0 or !live.has(entry))) free = index;
                }
                const index = free orelse return;
                self.oids[index] = oid;
                self.values[index] = value;
                self.cached[index] = value;
            }
        };

        /// Bitset over sequence slots. Past four words it also counts its
        /// members, so any() (asked for every statement: readOnly,
        /// detachedTransactionReadable) stays O(1) with thousands of
        /// sequences; four words or fewer keep the plain scan and size.
        pub const Set = struct {
            const words = (capacity + 63) / 64;
            const counted = words > 4;
            bits: [words]u64 = @splat(0),
            members: if (counted) u32 else void = if (counted) 0 else {},

            pub fn add(self: *Set, slot: usize) void {
                const mask = @as(u64, 1) << @intCast(slot % 64);
                if (counted) {
                    if (self.bits[slot / 64] & mask == 0) self.members += 1;
                }
                self.bits[slot / 64] |= mask;
            }
            pub fn remove(self: *Set, slot: usize) void {
                const mask = @as(u64, 1) << @intCast(slot % 64);
                if (counted) {
                    if (self.bits[slot / 64] & mask != 0) self.members -= 1;
                }
                self.bits[slot / 64] &= ~mask;
            }
            pub fn has(self: *const Set, slot: usize) bool {
                return self.bits[slot / 64] & (@as(u64, 1) << @intCast(slot % 64)) != 0;
            }
            pub fn any(self: *const Set) bool {
                if (counted) return self.members != 0;
                for (self.bits) |word| if (word != 0) return true;
                return false;
            }
            pub fn merge(self: *Set, other: *const Set) void {
                for (&self.bits, other.bits) |*word, more| word.* |= more;
                if (counted) {
                    var total: u32 = 0;
                    for (self.bits) |word| total += @popCount(word);
                    self.members = total;
                }
            }
        };
    };
}
