//! Vector pipeline (docs/SQL_VECTOR_PIPELINE.md): a bound expression tree is
//! compiled once per statement into a flat program of operations over typed
//! blocks of the committed narrow projection, then interpreted block by block.
//! A statement whose every node compiles runs here; any other statement is
//! not admitted and keeps the existing path unchanged.
//!
//! Stage 2: a dimension joined on its primary key from a fact column (inner
//! or LEFT): its attributes are gathers through a dense key -> slot map.
//!
//! Stage 2: a TEXT/VARCHAR column with an active dictionary (u16 codes in its
//! projection): a predicate over that column alone is evaluated once per
//! dictionary entry by the row path's evaluator and tested by code per lane;
//! GROUP BY it takes dense ids from codes (groups sorted as the row path).
//!
//! Stage 1: one table, integral and DATE columns, WHERE, aggregates and
//! GROUP BY (dense group ids from the keys' intervals, or a hash table when
//! the key domain is wide but the groups fit), and ORDER BY ... LIMIT k as a
//! bounded heap over the key registers, and WHERE for a plain SELECT (the
//! selected slots, in scan order, up to LIMIT).
//!
//! Values are virtual until an operation needs their lanes: a plain column
//! compared with a constant (or an IN list) never leaves its stored width
//! (offset-space masks, the presence filter), a constant operand is an
//! immediate, and a column is decoded at most once per block.

const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.sig");
const ast = @import("ast.sig");
const storage = @import("storage.sig");
const expr = @import("expr.sig");
const binder = @import("binder.sig");
const value_module = @import("value.sig");

const Error = types.Error;
const none = ast.none;
const Session = value_module.Session;

/// Off: every statement keeps the existing path (differential contracts).
pub var enabled: bool = true;

/// The interpreter's operations.
pub const OpCode = enum(u8) {
    load, constant, null_constant,
    arith, neg, cast,
    compare, narrow, is_null, is_not_null, test_bool, bool_constant,
    in_list, and_op, or_op, not_op,
    mask_true, mask_not_false, mask_not_true, mask_null, mask_copy,
    copy, set_null, nullif,
    accumulate,
    group_ids, group_count, top_k, collect,
    dim_probe, dim_load, dim_truth, code_truth, prefix_test, in_set,
};

/// On: IN sets use their last form (sorted row handles) whatever fits, so
/// the differential contract runs it.
pub var set_handles_only: bool = false;
/// On: IN sets that are not row handles are sorted values (no bitmap, no
/// hash), for the same reason.
pub var set_sorted_only: bool = false;

/// Signed division by an invariant divisor d, 2 <= |d| < 2^62, as a
/// multiply-high and a shift (Hacker's Delight, figure 10-1): the same
/// quotient as @divTrunc for every i64 dividend.
pub const Magic = struct { multiplier: i64, shift: u6 };

pub fn magicFor(d: i64) Magic {
    const two63: u64 = 1 << 63;
    const ad: u64 = @abs(d);
    const t: u64 = two63 + (@as(u64, @bitCast(d)) >> 63);
    const anc: u64 = t - 1 - t % ad;
    var p: u32 = 63;
    var q1: u64 = two63 / anc;
    var r1: u64 = two63 - q1 * anc;
    var q2: u64 = two63 / ad;
    var r2: u64 = two63 - q2 * ad;
    while (true) {
        p += 1;
        q1 *%= 2;
        r1 *%= 2;
        if (r1 >= anc) {
            q1 +%= 1;
            r1 -%= anc;
        }
        q2 *%= 2;
        r2 *%= 2;
        if (r2 >= ad) {
            q2 +%= 1;
            r2 -%= ad;
        }
        const delta = ad - r2;
        if (!(q1 < delta or (q1 == delta and r1 == 0))) break;
    }
    var multiplier: i64 = @bitCast(q2 +% 1);
    if (d < 0) multiplier = 0 -% multiplier;
    return .{ .multiplier = multiplier, .shift = @intCast(p - 64) };
}

/// Unsigned division of x in [0, 2^31) by 1 < d < 2^31: q = (x * m) >> s with
/// m = ceil(2^(31 + l) / d), l = ceil(log2 d), m < 2^32 (Granlund-Montgomery,
/// N = 31): exact for every such x, and the product fits u64.
pub fn magic31For(d: i64) Magic {
    const ud: u64 = @intCast(d);
    const l: u6 = @intCast(64 - @clz(ud - 1));
    const s: u6 = 31 + l;
    const m: u64 = ((@as(u64, 1) << s) + ud - 1) / ud;
    return .{ .multiplier = @intCast(m), .shift = s };
}

pub inline fn divide31(x: i64, magic: Magic) i64 {
    const ux: u64 = @as(u32, @truncate(@as(u64, @bitCast(x))));
    return @intCast((ux *% @as(u64, @intCast(magic.multiplier))) >> magic.shift);
}

/// Whether `magicFor` covers d.
pub fn magicDivisor(d: i64) bool {
    return d != std.math.minInt(i64) and @abs(d) >= 2 and @abs(d) < (1 << 62);
}

/// n / d truncated, with d's magic number.
pub inline fn divideMagic(n: i64, d: i64, magic: Magic) i64 {
    var q: i64 = @truncate((@as(i128, magic.multiplier) * n) >> 64);
    if (d > 0 and magic.multiplier < 0) q +%= n;
    if (d < 0 and magic.multiplier > 0) q -%= n;
    q >>= magic.shift;
    return q + @intFromBool(q < 0);
}

/// `Leaf` is the scan kernels' narrow predicate (column op constant, IN,
/// NOT IN); `leafCompile` compiles one conjunct into it and `leafMask`
/// evaluates it for up to 64 slots in offset space with the presence filter.
pub fn Vector(comptime config: types.Config, comptime Leaf: type, comptime leafCompile: anytype, comptime leafMask: anytype) type {
    const S = storage.Storage(config);
    const V = types.Values(config);
    const E = expr.Eval(config);
    const B = binder.Binder(config);
    const Ast = ast.Ast(config);
    const Io = value_module.Io(config);
    return struct {
        pub const block_rows: usize = 256;
        pub const words = block_rows / 64;
        pub const Mask = [words]u64;
        pub const max_ops = 256;
        pub const max_values = 16;
        pub const max_bools = 16;
        pub const max_narrow = 32;
        /// Dense group ids: the product of the keys' radices.
        pub const max_dense_groups: usize = 1 << 16;
        const no_reg: u8 = 0xff;
        /// Bool register 0 is the block's active selection.
        const base_reg: u8 = 0;

        /// Value kinds: the declared result type decides the range check.
        /// `code`: a dictionary code of a text column (not ordered by value).
        pub const Kind = enum(u8) { int2, int4, int8, date, code };

        pub const Code = OpCode;

        pub const Op = struct {
            code: Code,
            dst: u8 = 0,
            a: u8 = 0,
            /// no_reg: the right operand is the immediate `value`.
            b: u8 = no_reg,
            act: u8 = base_reg,
            kind: Kind = .int8,
            /// The operation may raise (overflow, range, division): the
            /// interval analysis could not prove it cannot.
            check: bool = false,
            op: ast.Op = .eq,
            column: u16 = 0,
            value: i64 = 0,
            list_head: u16 = 0,
            list_count: u8 = 0,
            /// Division or modulo by an immediate with a magic number.
            magic: bool = false,
            magic_multiplier: i64 = 0,
            magic_shift: u8 = 0,
            /// The dividend's interval is within [0, 2^31) and 1 < d < 2^31:
            /// `magic31For` (a 32x32->64 multiply) instead of `magicFor`.
            magic31: bool = false,
            /// The left operand is column `column` at its stored width (not
            /// a register): `.arith` add/sub/mul with an immediate, no check.
            a_column: bool = false,
        };

        pub const Interval = struct { lo: i128, hi: i128 };

        pub const AggSpec = struct {
            kind: ast.Agg,
            /// int2/int4 SUM: an int8 result the row path adds with an
            /// overflow check; admitted only when no prefix can overflow.
            int8_result: bool,
            date: bool,
            /// A block's sum of this argument fits i64.
            block_i64: bool,
            /// Grouped: no FILTER, so the aggregate sees every selected row and
            /// its group array counts NULL inputs; the count is rows - that.
            full: bool = false,
        };

        /// A GROUP BY key: digit 0 is NULL, digit d >= 1 is `lo + d - 1`; the
        /// group id is the sum of digit * stride, the first key most
        /// significant, so ids ascend in the row path's group order
        /// (`GroupSorter`: NULL first, then ascending values).
        pub const CodePredicate = struct { node: u16, column: u16 };

        /// A prefix test of `column` against the text literal `literal`.
        /// `flip`: `node` is the negated form (NOT LIKE, NOT IN); the test is
        /// the positive one, and confirmation flips the node's answer.
        pub const PrefixPredicate = struct { node: u16, column: u16, literal: u16, op: PrefixOp, flip: bool = false };

        /// The comparison a prefix test makes (the column on the left).
        pub const PrefixOp = enum(u8) { eq, ne, lt, le, gt, ge, like };

        /// Prefix tests one statement may hold (a text IN list takes one per
        /// item, BETWEEN two).
        pub const max_prefix_tests = 16;

        /// `x IN (SELECT ...)` over the subquery block `plan` (the node's
        /// `integer`); the executor admits it (uncorrelated, one integer
        /// column) and loads it.
        pub const SetPredicate = struct { node: u16, plan: u16 };
        pub const max_sets = 4;

        /// An IN set once loaded: a bit per value from `low` (`bits`), or a
        /// hash table of the values (`hash`: power-of-two slots, linear
        /// probing, `set_low` the empty marker), or the sorted values
        /// (`keys`, when no marker exists), or, when none fit the
        /// workspace, the subquery's sorted row handles over `cells`.
        pub const SetForm = enum(u8) { unloaded, bits, hash, keys, handles, failed };

        /// The hash form's slot for a value (Fibonacci hashing).
        pub inline fn setSlot(x: i64, shift: u6) usize {
            return @intCast((@as(u64, @bitCast(x)) *% 0x9e3779b97f4a7c15) >> shift);
        }

        /// Loads IN set `index` into `groups` (the executor's callback).
        pub const SetLoader = *const fn (context: *anyopaque, index: usize, groups: *Groups) Error!void;

        pub const KeySpec = struct {
            kind: Kind,
            lo: i64,
            /// span + 1 (NULL), saturated.
            radix: u64,
            stride: u32 = 0,
            /// The key's value register, live until `group_ids` / `top_k`.
            reg: u8 = 0,
            /// ORDER BY keys: direction and NULL placement.
            descending: bool = false,
            nulls_first: bool = false,
            /// A dictionary key's text column.
            column: u16 = 0,
            /// A joined dimension's attribute (its digits by key, `dim_digits`).
            dim_column: ?u16 = null,
        };

        /// Per-group state, `groups` entries per array: selected rows (a group
        /// exists when this is not zero), and for each aggregate its input
        /// count and its total (SUM, AVG) or extreme (MIN, MAX).
        pub const Groups = struct {
            rows: []i64 = &.{},
            counts: [config.columns][]i64 = undefined,
            totals: [config.columns][]i64 = undefined,
            /// Hashed ids: open addressing (group + 1, 0 empty), each group's
            /// key values and NULL bits, groups in first-seen order.
            slots: []u32 = &.{},
            key_values: [config.columns][]i64 = undefined,
            key_nulls: []u32 = &.{},
            used: usize = 0,
            /// Top-K: a max-heap of `limit` entries (the worst at the root) in
            /// key_values / key_nulls, with each entry's slot; one spare entry.
            heap_slots: []u32 = &.{},
            limit: usize = 0,
            /// Collect: the selected slots in scan order, at most `limit`; the
            /// scan stops once `done`. `overflow`: a row past `out`'s room.
            out: []u32 = &.{},
            out_count: usize = 0,
            done: bool = false,
            overflow: bool = false,
            /// The slot of the last collected lane (or of the one past the
            /// room when `overflow`): where the row path's scan stopped.
            last_slot: u32 = 0,
            /// The joined dimension by key index (`dim_low` + index), one entry
            /// more for keys out of range: whether a row has the key, and each
            /// gathered attribute's value and NULL flag.
            dim_present: []const u8 = &.{},
            dim_values: [config.columns][]const i64 = undefined,
            dim_nulls: [config.columns][]const u8 = undefined,
            /// No key with a row has this attribute NULL: a lane's NULL is its
            /// key's absence (`dim_absent`), no flag to read.
            dim_null_free: [config.columns]bool = @splat(false),
            /// Dense ids: per GROUP BY key that is a dimension attribute, its
            /// digit by key entry (`x - lo + 1`, 0 for NULL or no row); keys
            /// in `dim_digit_keys` take them, and attributes in `dim_skip` are
            /// not loaded (the key was their only use).
            dim_digits: [config.columns][]const u32 = undefined,
            dim_digit_keys: u64 = 0,
            dim_skip: u64 = 0,
            dim_low: i64 = 0,
            /// Per code predicate: each entry's state (0 FALSE, 1 TRUE, 2 NULL,
            /// 3 raises with `code_errors`), one more entry for a NULL value.
            code_states: [8][]const u8 = undefined,
            code_errors: [8][]const u16 = undefined,
            /// Per dimension predicate (`dim_truth`), by key entry: 0 FALSE,
            /// 1 TRUE, 2 NULL, 3 raises (`dim_errors`); the last entry is
            /// the NULL-extended row (no dimension row).
            dim_states: [8][]const u8 = undefined,
            dim_errors: [8][]const u16 = undefined,
            /// No entry is NULL or raises: a state is the TRUE bit.
            dim_plain: [8]bool = @splat(false),
            /// The one entry a predicate holds for (all others FALSE, none
            /// raising), or -1: then a code compare stands for the table.
            code_single: [8]i32 = @splat(-1),
            /// Per predicate: a TRUE bit per entry (word reads), and whether
            /// no entry is UNKNOWN or raises (the NULL entry aside).
            code_true: [8][]const u64 = undefined,
            code_plain: [8]bool = @splat(false),
            /// Per prefix predicate: the prefix bits it needs (`value` under
            /// `mask`), and whether a match is exact (else the row path
            /// confirms each candidate). `source` decodes literals there.
            prefix_value: [max_prefix_tests]u64 = undefined,
            prefix_mask: [max_prefix_tests]u64 = undefined,
            prefix_exact: [max_prefix_tests]bool = undefined,
            source: []const u8 = "",
            /// IN sets (`in_set` by index), loaded by `set_loader` at the
            /// first lane that evaluates one.
            set_form: [max_sets]SetForm = @splat(.unloaded),
            set_bits: [max_sets][]const u64 = undefined,
            set_keys: [max_sets][]const i64 = undefined,
            set_handles: [max_sets][]const u32 = undefined,
            set_cells: [*]const V.Cell = undefined,
            set_low: [max_sets]i64 = undefined,
            set_span: [max_sets]u64 = undefined,
            set_shift: [max_sets]u6 = undefined,
            /// The subquery returned no row / a NULL among its rows.
            set_empty: [max_sets]bool = undefined,
            set_has_null: [max_sets]bool = undefined,
            set_error: [max_sets]u16 = undefined,
            set_loader: ?SetLoader = null,
            set_context: *anyopaque = undefined,
        };

        pub const AggResult = struct {
            count: i64 = 0,
            integer: i64 = 0,
            wide: i128 = 0,
            has_value: bool = false,
            value: i64 = 0,
        };

        pub const Program = struct {
            ops: [max_ops]Op = undefined,
            len: usize = 0,
            /// Conjuncts applied before the program, in offset space.
            leaves: [config.predicates]Leaf = undefined,
            leaf_count: usize = 0,
            /// Narrow comparisons inside the program (op `narrow`, by index).
            narrow: [max_narrow]Leaf = undefined,
            narrow_count: usize = 0,
            values_used: u8 = 0,
            bools_used: u8 = 1,
            aggs: [config.columns]AggSpec = undefined,
            agg_count: usize = 0,
            agg_index: [config.columns]u8 = undefined,
            keys: [config.columns]KeySpec = undefined,
            key_count: usize = 0,
            /// Product of the key radices (saturated): the dense id domain.
            domain: u64 = 0,
            /// Chosen by the caller before the run: dense ids 0..groups, or a
            /// hash table holding at most `groups` groups.
            hashed: bool = false,
            groups: usize = 0,
            /// ORDER BY ... LIMIT: `keys` are the sort keys.
            top: bool = false,
            /// A plain SELECT's WHERE: `selection` is the selected rows'
            /// register, read by the LIMIT cut of a raising block.
            collect: bool = false,
            selection: u8 = 0,
            /// Scan from a synchronized scan's shared start (a plain SELECT
            /// without ORDER BY, as the row path's physical scan).
            synchronize: bool = false,
            /// Predicates over one dictionary column (`code_truth` by index).
            code_preds: [8]CodePredicate = undefined,
            /// Predicates over the joined dimension's columns alone
            /// (`dim_truth` by index): their nodes, evaluated once per key.
            dim_preds: [8]u16 = undefined,
            dim_pred_count: usize = 0,
            code_count: usize = 0,
            /// A comparison, BETWEEN or prefix LIKE over a prefix-form text
            /// column (`prefix_test` by index); literals are resolved by the
            /// caller.
            prefix_preds: [max_prefix_tests]PrefixPredicate = undefined,
            prefix_count: usize = 0,
            /// `x IN (SELECT ...)` (`in_set` by index): admitted only when
            /// no other operation may raise (`may_raise`), so the subquery
            /// runs at the lane where the row path runs it.
            set_preds: [max_sets]SetPredicate = undefined,
            set_count: usize = 0,
            /// An operation that may raise was emitted (a checked operation,
            /// a dictionary or prefix predicate the row path evaluates).
            may_raise: bool = false,
            /// A GROUP BY key is a dictionary code: groups are sorted by key
            /// cells (codes are not ordered by value).
            sort_groups: bool = false,
            /// Some WHERE conjunct may raise (one over fact columns alone).
            where_raises: bool = false,
            fact_where_raises: bool = false,
            /// A joined dimension (`dim_probe` / `dim_load`) and the dimension
            /// columns it gathers.
            joined: bool = false,
            dim_columns: u64 = 0,
            /// Uses of each dimension attribute's register (a key and nothing
            /// else: its load can give way to digits by key).
            dim_uses: [config.columns]u8 = @splat(0),
        };

        pub const Stats = struct {
            /// Visible rows of the scanned blocks.
            rows: usize = 0,
            blocks: usize = 0,
            gathered_batches: usize = 0,
            skipped_blocks: usize = 0,
            ops: usize = 0,
            column_bytes: usize = 0,
            leaf_rejected: usize = 0,
        };

        const kind_ranges = [_]Interval{
            .{ .lo = -32768, .hi = 32767 },
            .{ .lo = -2147483648, .hi = 2147483647 },
            .{ .lo = -9223372036854775808, .hi = 9223372036854775807 },
            .{ .lo = -2147483648, .hi = 2147483647 },
            .{ .lo = 0, .hi = 32767 },
        };

        fn kindOf(ty: types.Type) ?Kind {
            return switch (ty) {
                .int2 => .int2,
                .int4 => .int4,
                .int8 => .int8,
                .date => .date,
                else => null,
            };
        }

        fn typeOf(kind: Kind) types.Type {
            return switch (kind) { .int2 => .int2, .int4 => .int4, .int8 => .int8, .date => .date, .code => .text };
        }

        fn integralKind(kind: Kind) bool {
            return kind != .date and kind != .code;
        }

        // ---- compiler -----------------------------------------------------

        /// A compiled value: in a register, or still virtual (a plain column
        /// not decoded yet, an integer constant, a NULL constant).
        const Value = struct {
            reg: u8 = no_reg,
            column: ?u16 = null,
            /// A dimension column not gathered yet.
            dim_column: ?u16 = null,
            literal: ?i64 = null,
            is_null: bool = false,
            kind: Kind,
            range: Interval,
            raises: bool = false,
        };
        const Truth = struct { reg: u8, raises: bool };

        pub const Compiler = struct {
            pool: *const Ast.Pool,
            table: *const S.Table,
            session: ?*const Session,
            program: *Program,
            free_values: u32 = (1 << max_values) - 1,
            free_bools: u32 = ((1 << max_bools) - 1) & ~@as(u32, 1),
            /// A chain's value so far, read by its next run's `chain_carry` leaf.
            carry: ?Value = null,
            /// Operands of AND / OR chains being compiled (`flatten`), a
            /// stack: each chain holds [base, flat_len) while it runs.
            flat: [512]u16 = undefined,
            flat_len: usize = 0,
            /// Column -> its decoded register (pinned for the program).
            loaded: [config.columns]u8 = @splat(no_reg),
            pinned: u32 = 0,
            /// The joined dimension (relation 1), when the program has one.
            dim: ?*const S.Table = null,
            dim_loaded: [config.columns]u8 = @splat(no_reg),

            fn node(c: *const Compiler, id: u16) *const ast.Node {
                return &c.pool.nodes[id];
            }

            fn emit(c: *Compiler, op: Op) ?void {
                if (c.program.len == max_ops) return null;
                c.program.ops[c.program.len] = op;
                c.program.len += 1;
                // (`accumulate` uses `check` for counting rows.)
                const checked = op.check and (op.code == .arith or op.code == .neg or op.code == .cast);
                if (checked or op.code == .code_truth or op.code == .prefix_test) c.program.may_raise = true;
            }

            fn valueReg(c: *Compiler) ?u8 {
                if (c.free_values == 0) return null;
                const reg: u8 = @intCast(@ctz(c.free_values));
                c.free_values &= ~(@as(u32, 1) << @intCast(reg));
                c.program.values_used = @max(c.program.values_used, reg + 1);
                return reg;
            }

            fn boolReg(c: *Compiler) ?u8 {
                if (c.free_bools == 0) return null;
                const reg: u8 = @intCast(@ctz(c.free_bools));
                c.free_bools &= ~(@as(u32, 1) << @intCast(reg));
                c.program.bools_used = @max(c.program.bools_used, reg + 1);
                return reg;
            }

            fn release(c: *Compiler, v: Value) void {
                if (v.reg == no_reg) return;
                if (c.pinned & (@as(u32, 1) << @intCast(v.reg)) != 0) return;
                c.free_values |= @as(u32, 1) << @intCast(v.reg);
            }

            fn freeBool(c: *Compiler, reg: u8) void {
                if (reg != base_reg) c.free_bools |= @as(u32, 1) << @intCast(reg);
            }

            /// The value's lanes in a register.
            fn materialize(c: *Compiler, v: *Value) ?u8 {
                if (v.reg != no_reg) return v.reg;
                if (v.dim_column) |column| {
                    c.program.dim_uses[column] +|= 1;
                    if (c.dim_loaded[column] == no_reg) {
                        const reg = c.valueReg() orelse return null;
                        c.emit(.{ .code = .dim_load, .dst = reg, .column = column, .kind = v.kind }) orelse return null;
                        if (column >= 64) return null;
                        c.program.dim_columns |= @as(u64, 1) << @intCast(column);
                        c.dim_loaded[column] = reg;
                        c.pinned |= @as(u32, 1) << @intCast(reg);
                    }
                    v.reg = c.dim_loaded[column];
                    return v.reg;
                }
                if (v.column) |column| {
                    if (c.loaded[column] == no_reg) {
                        const reg = c.valueReg() orelse return null;
                        c.emit(.{ .code = .load, .dst = reg, .column = column, .kind = v.kind }) orelse return null;
                        c.loaded[column] = reg;
                        c.pinned |= @as(u32, 1) << @intCast(reg);
                    }
                    v.reg = c.loaded[column];
                    return v.reg;
                }
                const reg = c.valueReg() orelse return null;
                if (v.is_null) {
                    c.emit(.{ .code = .null_constant, .dst = reg, .kind = v.kind }) orelse return null;
                } else {
                    c.emit(.{ .code = .constant, .dst = reg, .kind = v.kind, .value = v.literal.? }) orelse return null;
                }
                v.reg = reg;
                return reg;
            }

            /// A register the next operation may overwrite: the value's own
            /// temporary, or a fresh one (pinned columns and virtual values).
            fn target(c: *Compiler, v: *Value) ?u8 {
                if (v.reg != no_reg and c.pinned & (@as(u32, 1) << @intCast(v.reg)) == 0) return v.reg;
                return c.valueReg();
            }

            fn columnKind(c: *const Compiler, n: *const ast.Node) ?Kind {
                if (n.level != 0 or n.relation != 0 or n.column >= c.table.column_count) return null;
                return switch (c.table.columns[n.column].data_type) {
                    // Codes compare equal only to codes of the same column.
                    .text, .varchar => if (S.textCodes(c.table, n.column) != null and n.column < 64) .code else null,
                    .integer, .integer32, .smallint => kindOf(n.ty),
                    .date => if (n.ty == .date) .date else null,
                    else => null,
                };
            }

            fn literal(kind: Kind, k: i64) Value {
                return .{ .literal = k, .kind = kind, .range = .{ .lo = k, .hi = k } };
            }

            fn nullValue(kind: Kind) Value {
                return .{ .is_null = true, .kind = kind, .range = .{ .lo = 0, .hi = 0 } };
            }

            /// An integer value for the lanes of `act`.
            pub fn value(c: *Compiler, id: u16, act: u8) ?Value {
                if (id == none) return null;
                const n = c.node(id);
                if (n.date_bound and n.ty == .date) return literal(.date, n.integer);
                switch (n.kind) {
                    .column => {
                        if (n.relation == 1 and n.level == 0) {
                            const dim = c.dim orelse return null;
                            if (n.column >= dim.column_count) return null;
                            const kind: Kind = switch (dim.columns[n.column].data_type) {
                                .integer, .integer32, .smallint => kindOf(n.ty) orelse return null,
                                .date => if (n.ty == .date) .date else return null,
                                else => return null,
                            };
                            const codec = dim.scan_codec[n.column];
                            const range: Interval = if (codec.known) .{ .lo = codec.low, .hi = codec.high } else .{ .lo = 0, .hi = 0 };
                            return .{ .dim_column = n.column, .kind = kind, .range = range };
                        }
                        const kind = c.columnKind(n) orelse return null;
                        const codec = c.table.scan_codec[n.column];
                        const range: Interval = if (kind == .code)
                            .{ .lo = 0, .hi = @max(@as(i128, codec.dict_count), 1) - 1 }
                        else if (codec.known) .{ .lo = codec.low, .hi = codec.high } else .{ .lo = 0, .hi = 0 };
                        return .{ .column = n.column, .kind = kind, .range = range };
                    },
                    .int_literal => {
                        const kind = kindOf(n.ty) orelse .int8;
                        if (!integralKind(kind)) return null;
                        return literal(kind, n.integer);
                    },
                    .null_literal => return nullValue(kindOf(n.ty) orelse .int8),
                    .param => {
                        const kind = kindOf(n.ty) orelse return null;
                        if (!integralKind(kind)) return null;
                        const active = c.session orelse return null;
                        const raw = active.params orelse return null;
                        if (n.integer < 1 or n.integer > config.statement_parameters) return null;
                        const cells: *const [config.statement_parameters]V.Cell = @ptrCast(@alignCast(raw));
                        return switch (cells[@intCast(n.integer - 1)]) {
                            .integer => |bound| literal(kind, bound),
                            .null_value => nullValue(kind),
                            else => null,
                        };
                    },
                    .unary => {
                        if (n.op == .pos) return c.value(n.a, act);
                        if (n.op != .neg) return null;
                        const kind = kindOf(n.ty) orelse return null;
                        if (!integralKind(kind)) return null;
                        var inner = c.value(n.a, act) orelse return null;
                        if (!integralKind(inner.kind)) return null;
                        const range: Interval = .{ .lo = -inner.range.hi, .hi = -inner.range.lo };
                        const check = !fits(range, kind_ranges[@intFromEnum(kind)]) or inner.range.lo <= kind_ranges[2].lo;
                        const source = c.materialize(&inner) orelse return null;
                        const dst = c.target(&inner) orelse return null;
                        c.emit(.{ .code = .neg, .dst = dst, .a = source, .act = act, .kind = kind, .check = check }) orelse return null;
                        return .{ .reg = dst, .kind = kind, .range = clamp(range, kind), .raises = inner.raises or check };
                    },
                    .binary => switch (n.op) {
                        .add, .sub, .mul, .div, .mod => return c.arithmetic(n, act),
                        else => return null,
                    },
                    .cast => {
                        if (n.domain_cast or n.enum_cast or n.flat_record_cast or n.typmod == ast.mysql_integer_cast_typmod) return null;
                        const kind = kindOf(n.ty) orelse return null;
                        if (!integralKind(kind)) return null;
                        var inner = c.value(n.a, act) orelse return null;
                        if (!integralKind(inner.kind)) return null;
                        if (fits(inner.range, kind_ranges[@intFromEnum(kind)])) {
                            // Widening, or narrowing the hull already fits: the
                            // same lanes under the new type.
                            inner.kind = kind;
                            return inner;
                        }
                        const source = c.materialize(&inner) orelse return null;
                        const dst = c.target(&inner) orelse return null;
                        c.emit(.{ .code = .cast, .dst = dst, .a = source, .act = act, .kind = kind, .check = true }) orelse return null;
                        return .{ .reg = dst, .kind = kind, .range = clamp(inner.range, kind), .raises = true };
                    },
                    .case_expr => return c.caseValue(n, act),
                    .coalesce => return c.coalesceValue(n, act),
                    .function => switch (n.func) {
                        // A long chain (planner lane, Func.chain): its runs in
                        // written order, each a left-deep tree of at most
                        // chain_step terms starting from the run before (the
                        // `chain_carry` leaf). A loop over the runs: no new
                        // recursion over the chain's length.
                        .chain => {
                            var run = n.b;
                            if (run == none) return null;
                            const saved = c.carry;
                            defer c.carry = saved;
                            var current = c.value(run, act) orelse return null;
                            run = c.node(run).next;
                            while (run != none) : (run = c.node(run).next) {
                                c.carry = current;
                                current = c.value(run, act) orelse return null;
                            }
                            return current;
                        },
                        .chain_carry => return c.carry,
                        else => return null,
                    },
                    .nullif => {
                        const kind = kindOf(n.ty) orelse return null;
                        // A comparison-only cast on the left keeps the row path.
                        if (n.ty != c.node(n.a).ty) return null;
                        var left = c.value(n.a, act) orelse return null;
                        var right = c.value(n.b, act) orelse return null;
                        if (integralKind(left.kind) != integralKind(right.kind) or integralKind(left.kind) != integralKind(kind)) return null;
                        const a = c.materialize(&left) orelse return null;
                        const b = c.materialize(&right) orelse return null;
                        const dst = c.target(&left) orelse return null;
                        c.emit(.{ .code = .nullif, .dst = dst, .a = a, .b = b, .act = act, .kind = kind }) orelse return null;
                        c.release(right);
                        return .{ .reg = dst, .kind = kind, .range = left.range, .raises = left.raises or right.raises };
                    },
                    else => return null,
                }
            }

            fn arithmetic(c: *Compiler, n: *const ast.Node, act: u8) ?Value {
                const kind = kindOf(n.ty) orelse return null;
                if (!integralKind(kind)) return null;
                var left = c.value(n.a, act) orelse return null;
                var right = c.value(n.b, act) orelse return null;
                if (!integralKind(left.kind) or !integralKind(right.kind)) return null;
                // x + 0, x - 0, x * 1, x / 1: the same lanes under the result type.
                if (right.literal) |k| {
                    if (((n.op == .add or n.op == .sub) and k == 0) or ((n.op == .mul or n.op == .div) and k == 1)) {
                        left.kind = kind;
                        left.raises = left.raises or right.raises;
                        return left;
                    }
                }
                const l = left.range;
                const r = right.range;
                var range: Interval = undefined;
                var check = false;
                switch (n.op) {
                    .add => range = .{ .lo = l.lo + r.lo, .hi = l.hi + r.hi },
                    .sub => range = .{ .lo = l.lo - r.hi, .hi = l.hi - r.lo },
                    .mul => {
                        const products = [_]i128{ l.lo * r.lo, l.lo * r.hi, l.hi * r.lo, l.hi * r.hi };
                        range = .{ .lo = @min(@min(products[0], products[1]), @min(products[2], products[3])), .hi = @max(@max(products[0], products[1]), @max(products[2], products[3])) };
                    },
                    .div => {
                        if (r.lo <= 0 and r.hi >= 0) check = true;
                        if (r.lo <= -1 and r.hi >= -1 and l.lo <= kind_ranges[2].lo) check = true;
                        if (r.lo > 0 or r.hi < 0) {
                            // Truncating division is monotonic in each operand on
                            // a divisor interval of one sign: the corners bound it.
                            const q = [_]i128{ @divTrunc(l.lo, r.lo), @divTrunc(l.lo, r.hi), @divTrunc(l.hi, r.lo), @divTrunc(l.hi, r.hi) };
                            range = .{ .lo = @min(@min(q[0], q[1]), @min(q[2], q[3])), .hi = @max(@max(q[0], q[1]), @max(q[2], q[3])) };
                        } else {
                            const bound: i128 = @intCast(@max(@abs(l.lo), @abs(l.hi)));
                            range = .{ .lo = -bound, .hi = bound };
                        }
                    },
                    .mod => {
                        if (r.lo <= 0 and r.hi >= 0) check = true;
                        const divisor = @max(@abs(r.lo), @abs(r.hi));
                        const dividend = @max(@abs(l.lo), @abs(l.hi));
                        // |x % d| < |d|, and never above |x|.
                        const bound: i128 = @intCast(@min(@max(divisor, 1) - 1, dividend));
                        range = .{ .lo = if (l.lo < 0) -bound else 0, .hi = if (l.hi > 0) bound else 0 };
                    },
                    else => return null,
                }
                if (!fits(range, kind_ranges[@intFromEnum(kind)])) check = true;
                // A column not decoded yet under + - * with a constant that
                // cannot raise: read at its stored width by this operation.
                if (!check and right.literal != null and left.column != null and left.reg == no_reg and
                    c.loaded[left.column.?] == no_reg and (n.op == .add or n.op == .sub or n.op == .mul))
                {
                    const dst = c.valueReg() orelse return null;
                    c.emit(.{ .code = .arith, .dst = dst, .a = no_reg, .act = act, .kind = kind, .op = n.op, .value = right.literal.?, .column = left.column.?, .a_column = true }) orelse return null;
                    return .{ .reg = dst, .kind = kind, .range = clamp(range, kind), .raises = left.raises or right.raises };
                }
                const a = c.materialize(&left) orelse return null;
                var op: Op = .{ .code = .arith, .a = a, .act = act, .kind = kind, .check = check, .op = n.op };
                if (right.literal) |k| {
                    op.value = k;
                    if ((n.op == .div or n.op == .mod) and l.lo >= 0 and l.hi < (1 << 31) and k > 1 and k < (1 << 31)) {
                        const magic = magic31For(k);
                        op.magic = true;
                        op.magic31 = true;
                        op.magic_multiplier = magic.multiplier;
                        op.magic_shift = magic.shift;
                    } else if ((n.op == .div or n.op == .mod) and magicDivisor(k)) {
                        const magic = magicFor(k);
                        op.magic = true;
                        op.magic_multiplier = magic.multiplier;
                        op.magic_shift = magic.shift;
                    }
                } else op.b = c.materialize(&right) orelse return null;
                op.dst = c.target(&left) orelse return null;
                c.emit(op) orelse return null;
                c.release(right);
                return .{ .reg = op.dst, .kind = kind, .range = clamp(range, kind), .raises = left.raises or right.raises or check };
            }

            fn caseValue(c: *Compiler, n: *const ast.Node, act: u8) ?Value {
                const kind = kindOf(n.ty) orelse return null;
                const result = c.valueReg() orelse return null;
                var range: ?Interval = null;
                var raises = false;
                const remaining = c.boolReg() orelse return null;
                c.emit(.{ .code = .mask_copy, .dst = remaining, .a = act, .act = act }) orelse return null;
                var operand: ?Value = null;
                if (n.a != none) {
                    var subject = c.value(n.a, act) orelse return null;
                    _ = c.materialize(&subject) orelse return null;
                    raises = raises or subject.raises;
                    operand = subject;
                }
                var arm = n.b;
                while (arm != none) : (arm = c.node(arm).next) {
                    const when = c.node(arm);
                    if (when.kind != .when_arm) return null;
                    var condition: Truth = undefined;
                    if (operand) |subject| {
                        var candidate = c.value(when.a, remaining) orelse return null;
                        if (integralKind(candidate.kind) != integralKind(subject.kind)) return null;
                        const reg = c.boolReg() orelse return null;
                        var op: Op = .{ .code = .compare, .dst = reg, .a = subject.reg, .act = remaining, .op = .eq };
                        if (candidate.literal) |k| op.value = k else op.b = c.materialize(&candidate) orelse return null;
                        c.emit(op) orelse return null;
                        c.release(candidate);
                        condition = .{ .reg = reg, .raises = candidate.raises };
                    } else condition = c.truth(when.a, remaining) orelse return null;
                    const chosen = c.boolReg() orelse return null;
                    c.emit(.{ .code = .mask_true, .dst = chosen, .a = condition.reg, .act = remaining }) orelse return null;
                    c.emit(.{ .code = .mask_not_true, .dst = remaining, .a = condition.reg, .act = remaining }) orelse return null;
                    c.freeBool(condition.reg);
                    var arm_value = c.value(when.b, chosen) orelse return null;
                    if (integralKind(arm_value.kind) != integralKind(kind)) return null;
                    c.emitCopy(result, &arm_value, chosen) orelse return null;
                    c.release(arm_value);
                    c.freeBool(chosen);
                    range = join(range, arm_value.range);
                    raises = raises or condition.raises or arm_value.raises;
                }
                if (n.c != none) {
                    var otherwise = c.value(n.c, remaining) orelse return null;
                    if (integralKind(otherwise.kind) != integralKind(kind)) return null;
                    c.emitCopy(result, &otherwise, remaining) orelse return null;
                    c.release(otherwise);
                    range = join(range, otherwise.range);
                    raises = raises or otherwise.raises;
                } else {
                    c.emit(.{ .code = .set_null, .dst = result, .act = remaining }) orelse return null;
                }
                if (operand) |subject| c.release(subject);
                c.freeBool(remaining);
                return .{ .reg = result, .kind = kind, .range = range orelse .{ .lo = 0, .hi = 0 }, .raises = raises };
            }

            /// Lanes of `mask` take `source` (a register, or an immediate).
            fn emitCopy(c: *Compiler, dst: u8, source: *Value, mask: u8) ?void {
                if (source.is_null) return c.emit(.{ .code = .set_null, .dst = dst, .act = mask });
                if (source.literal) |k| return c.emit(.{ .code = .copy, .dst = dst, .act = mask, .value = k });
                const a = c.materialize(source) orelse return null;
                return c.emit(.{ .code = .copy, .dst = dst, .a = a, .b = 0, .act = mask });
            }

            fn coalesceValue(c: *Compiler, n: *const ast.Node, act: u8) ?Value {
                const kind = kindOf(n.ty) orelse return null;
                var item = n.b;
                if (item == none) return null;
                var first = c.value(item, act) orelse return null;
                if (integralKind(first.kind) != integralKind(kind)) return null;
                var range = first.range;
                var raises = first.raises;
                const result = c.valueReg() orelse return null;
                c.emitCopy(result, &first, act) orelse return null;
                c.release(first);
                const remaining = c.boolReg() orelse return null;
                c.emit(.{ .code = .mask_null, .dst = remaining, .a = result, .act = act }) orelse return null;
                item = c.node(item).next;
                while (item != none) : (item = c.node(item).next) {
                    var next_value = c.value(item, remaining) orelse return null;
                    if (integralKind(next_value.kind) != integralKind(kind)) return null;
                    c.emitCopy(result, &next_value, remaining) orelse return null;
                    c.emit(.{ .code = .mask_null, .dst = remaining, .a = result, .act = remaining }) orelse return null;
                    c.release(next_value);
                    range = join(range, next_value.range).?;
                    raises = raises or next_value.raises;
                }
                c.freeBool(remaining);
                return .{ .reg = result, .kind = kind, .range = range, .raises = raises };
            }

            fn narrowLeaf(c: *Compiler, leaf: Leaf, act: u8) ?Truth {
                if (c.program.narrow_count == max_narrow) return null;
                const reg = c.boolReg() orelse return null;
                c.program.narrow[c.program.narrow_count] = leaf;
                c.emit(.{ .code = .narrow, .dst = reg, .act = act, .value = @intCast(c.program.narrow_count), .column = leaf.column }) orelse return null;
                c.program.narrow_count += 1;
                return .{ .reg = reg, .raises = false };
            }

            /// `col <op> 'literal'` (either side; `=`, `<>`, `<`, `<=`, `>`,
            /// `>=`) or `col LIKE 'literal'` (no ESCAPE, not ILIKE, not NOT
            /// LIKE) over a text column in the prefix form.
            fn prefixPredicate(c: *const Compiler, id: u16) ?PrefixPredicate {
                const n = c.node(id);
                const like = n.kind == .like;
                var op: PrefixOp = .like;
                if (like) {
                    if (n.c != none or n.insensitive) return null;
                } else {
                    if (n.kind != .binary) return null;
                    op = switch (n.op) {
                        .eq => .eq,
                        .ne => .ne,
                        .lt => .lt,
                        .le => .le,
                        .gt => .gt,
                        .ge => .ge,
                        else => return null,
                    };
                }
                var column_id = n.a;
                var literal_id = n.b;
                if (!like and c.node(column_id).kind == .text_literal) {
                    column_id = n.b;
                    literal_id = n.a;
                    // 'k' < col is col > 'k'.
                    op = switch (op) {
                        .lt => .gt,
                        .le => .ge,
                        .gt => .lt,
                        .ge => .le,
                        else => op,
                    };
                }
                const column = c.prefixColumn(column_id) orelse return null;
                if (c.node(literal_id).kind != .text_literal) return null;
                return .{ .node = id, .column = column, .literal = literal_id, .op = op, .flip = like and n.negated };
            }

            /// A text column in the prefix form, read directly. Every
            /// collation RAMSQL has is deterministic and sorts by code point
            /// (collation.sig), i.e. by UTF-8 bytes: `=`, LIKE and the order
            /// comparisons are byte comparisons under all of them.
            fn prefixColumn(c: *const Compiler, id: u16) ?u16 {
                const column = c.node(id);
                if (column.kind != .column or column.level != 0 or column.relation != 0 or column.column >= c.table.column_count) return null;
                switch (c.table.columns[column.column].data_type) {
                    .text, .varchar => {},
                    else => return null,
                }
                if (S.textPrefixes(c.table, column.column) == null) return null;
                return column.column;
            }

            /// Emits one prefix test.
            fn prefixTest(c: *Compiler, pred: PrefixPredicate, act: u8) ?u8 {
                if (c.program.prefix_count == c.program.prefix_preds.len) return null;
                const index = c.program.prefix_count;
                c.program.prefix_preds[index] = pred;
                c.program.prefix_count += 1;
                const reg = c.boolReg() orelse return null;
                c.emit(.{ .code = .prefix_test, .dst = reg, .act = act, .column = pred.column, .value = @intCast(index) }) orelse return null;
                return reg;
            }

            /// The text column a boolean expression reads, when it reads only
            /// that column (dictionary-coded) and constants through nodes whose
            /// value depends on their inputs alone. Past the depth bound, or on
            /// anything else, null: the expression keeps its other paths.
            fn dictionaryPredicate(c: *const Compiler, id: u16) ?u16 {
                var column: ?u16 = null;
                if (!c.dictionaryNodes(id, &column, 0, true)) return null;
                return column;
            }

            fn dictionaryNodes(c: *const Compiler, id: u16, column: *?u16, depth: usize, root: bool) bool {
                if (id == none) return true;
                if (depth > 32) return false;
                const n = c.node(id);
                switch (n.kind) {
                    .column => {
                        if (n.level != 0 or n.relation != 0 or n.column >= c.table.column_count) return false;
                        if (c.columnKind(n) != .code) return false;
                        if (column.*) |seen| if (seen != n.column) return false;
                        column.* = n.column;
                        return true;
                    },
                    .null_literal, .bool_literal, .int_literal, .text_literal, .param => {},
                    .unary, .binary, .and_op, .or_op, .not_op, .test_op, .between, .in_list, .like, .cast,
                    .case_expr, .when_arm, .coalesce, .nullif => {},
                    else => return false,
                }
                if (!c.dictionaryNodes(n.a, column, depth + 1, false) or !c.dictionaryNodes(n.b, column, depth + 1, false) or
                    !c.dictionaryNodes(n.c, column, depth + 1, false)) return false;
                // List siblings (IN items, CASE arms) hang off `next`; the root's
                // own `next` is not part of it.
                if (!root and !c.dictionaryNodes(n.next, column, depth + 1, false)) return false;
                return if (root) column.* != null else true;
            }

            /// A boolean expression over the joined dimension's columns alone
            /// (at least one) and constants, through nodes whose value
            /// depends on their inputs alone: its value is the key's.
            fn dimensionNodes(c: *const Compiler, id: u16, depth: usize, root: bool) bool {
                if (id == none) return !root;
                if (depth > 32) return false;
                const n = c.node(id);
                var seen = false;
                switch (n.kind) {
                    .column => {
                        if (n.level != 0 or n.relation != 1) return false;
                        seen = true;
                    },
                    .null_literal, .bool_literal, .int_literal, .text_literal, .param => {},
                    .unary, .binary, .and_op, .or_op, .not_op, .test_op, .between, .in_list, .like, .cast,
                    .case_expr, .when_arm, .coalesce, .nullif => {},
                    else => return false,
                }
                if (!c.dimensionNodes(n.a, depth + 1, false) or !c.dimensionNodes(n.b, depth + 1, false) or
                    !c.dimensionNodes(n.c, depth + 1, false)) return false;
                if (!root and !c.dimensionNodes(n.next, depth + 1, false)) return false;
                return if (root) seen or c.readsDimension(id, 0) else true;
            }

            fn readsDimension(c: *const Compiler, id: u16, depth: usize) bool {
                if (id == none or depth > 32) return false;
                const n = c.node(id);
                if (n.kind == .column) return n.relation == 1;
                return c.readsDimension(n.a, depth + 1) or c.readsDimension(n.b, depth + 1) or c.readsDimension(n.c, depth + 1) or
                    (depth != 0 and c.readsDimension(n.next, depth + 1));
            }

            /// Pushes the operands of an AND (OR) chain onto `flat`, in
            /// written order: nodes of the other kinds are operands. Depth-
            /// capped (a deeper chain node is one operand).
            fn flatten(c: *Compiler, id: u16, kind: ast.NodeKind, depth: usize) bool {
                const n = c.node(id);
                if (n.kind == kind and depth < 64) return c.flatten(n.a, kind, depth + 1) and c.flatten(n.b, kind, depth + 1);
                if (c.flat_len == c.flat.len) return false;
                c.flat[c.flat_len] = id;
                c.flat_len += 1;
                return true;
            }

            fn nonnullColumn(c: *const Compiler, column: u16) bool {
                return c.table.summary.columns[column].nonnull == c.table.summary.rows;
            }

            /// A three-valued truth for the lanes of `act`.
            pub fn truth(c: *Compiler, id: u16, act: u8) ?Truth {
                if (id == none) return null;
                if (c.prefixPredicate(id)) |pred| {
                    const reg = c.prefixTest(pred, act) orelse return null;
                    if (pred.flip) c.emit(.{ .code = .not_op, .dst = reg, .a = reg, .act = act }) orelse return null;
                    return .{ .reg = reg, .raises = false };
                }
                // `col BETWEEN 'a' AND 'b'`: two prefix tests, ANDed. A lane
                // either test leaves undecided is confirmed against the whole
                // BETWEEN, which is the AND of both.
                if (c.node(id).kind == .between and !c.node(id).symmetric and !c.node(id).negated) {
                    const n = c.node(id);
                    if (c.prefixColumn(n.a)) |column| if (c.node(n.b).kind == .text_literal and c.node(n.c).kind == .text_literal) {
                        const lower = c.prefixTest(.{ .node = id, .column = column, .literal = n.b, .op = .ge }, act) orelse return null;
                        const upper = c.prefixTest(.{ .node = id, .column = column, .literal = n.c, .op = .le }, act) orelse return null;
                        c.emit(.{ .code = .and_op, .dst = lower, .a = lower, .b = upper, .act = act, .value = 1 }) orelse return null;
                        c.freeBool(upper);
                        return .{ .reg = lower, .raises = false };
                    };
                }
                // `col IN ('a', 'b', ...)`: one equality test per item, ORed.
                // A candidate of any is confirmed against the whole IN, which
                // is the OR of all; NOT IN is that, then NOT.
                if (c.node(id).kind == .in_list) {
                    const n = c.node(id);
                    if (c.prefixColumn(n.a)) |column| {
                        var count: usize = 0;
                        var item = n.b;
                        while (item != none) : (item = c.node(item).next) {
                            if (c.node(item).kind != .text_literal) return null;
                            count += 1;
                        }
                        if (count == 0 or count > max_prefix_tests - c.program.prefix_count) return null;
                        var result: ?u8 = null;
                        item = n.b;
                        while (item != none) : (item = c.node(item).next) {
                            const reg = c.prefixTest(.{ .node = id, .column = column, .literal = item, .op = .eq, .flip = n.negated }, act) orelse return null;
                            if (result) |acc| {
                                // Every item ran on every lane: a plain OR.
                                c.emit(.{ .code = .or_op, .dst = acc, .a = acc, .b = reg, .act = act }) orelse return null;
                                c.freeBool(reg);
                            } else result = reg;
                        }
                        if (n.negated) c.emit(.{ .code = .not_op, .dst = result.?, .a = result.?, .act = act }) orelse return null;
                        return .{ .reg = result.?, .raises = false };
                    }
                }
                if (c.dim != null and c.dimensionNodes(id, 0, true)) {
                    if (c.program.dim_pred_count == c.program.dim_preds.len) return null;
                    const index = c.program.dim_pred_count;
                    c.program.dim_preds[index] = id;
                    c.program.dim_pred_count += 1;
                    const reg = c.boolReg() orelse return null;
                    c.emit(.{ .code = .dim_truth, .dst = reg, .act = act, .value = @intCast(index) }) orelse return null;
                    // A key whose row raises raises at its first selected row.
                    return .{ .reg = reg, .raises = true };
                }
                if (c.dictionaryPredicate(id)) |column| {
                    if (c.program.code_count == c.program.code_preds.len) return null;
                    const index = c.program.code_count;
                    c.program.code_preds[index] = .{ .node = id, .column = column };
                    c.program.code_count += 1;
                    const reg = c.boolReg() orelse return null;
                    c.emit(.{ .code = .code_truth, .dst = reg, .act = act, .column = column, .value = @intCast(index) }) orelse return null;
                    // An entry that raises raises at its first selected row.
                    return .{ .reg = reg, .raises = true };
                }
                const n = c.node(id);
                switch (n.kind) {
                    .bool_literal => {
                        const reg = c.boolReg() orelse return null;
                        c.emit(.{ .code = .bool_constant, .dst = reg, .act = act, .value = @intFromBool(n.boolean) }) orelse return null;
                        return .{ .reg = reg, .raises = false };
                    },
                    .null_literal => {
                        const reg = c.boolReg() orelse return null;
                        c.emit(.{ .code = .bool_constant, .dst = reg, .act = act, .value = 2 }) orelse return null;
                        return .{ .reg = reg, .raises = false };
                    },
                    .binary => switch (n.op) {
                        .eq, .ne, .lt, .le, .gt, .ge => {
                            var left = c.value(n.a, act) orelse return null;
                            var right = c.value(n.b, act) orelse return null;
                            if (integralKind(left.kind) != integralKind(right.kind) or left.kind == .code or right.kind == .code) return null;
                            var op = n.op;
                            if (left.literal != null and right.literal == null) {
                                const swap = left;
                                left = right;
                                right = swap;
                                op = switch (op) { .lt => .gt, .le => .ge, .gt => .lt, .ge => .le, else => op };
                            }
                            // A plain column against a constant stays in offset space.
                            if (left.column != null and left.reg == no_reg and right.literal != null and integralKind(left.kind)) {
                                const column = left.column.?;
                                return c.narrowLeaf(.{ .column = column, .op = op, .value = right.literal.?, .nonnull = c.nonnullColumn(column) }, act);
                            }
                            const a = c.materialize(&left) orelse return null;
                            const reg = c.boolReg() orelse return null;
                            var compare: Op = .{ .code = .compare, .dst = reg, .a = a, .act = act, .op = op };
                            if (right.literal) |k| compare.value = k else compare.b = c.materialize(&right) orelse return null;
                            c.emit(compare) orelse return null;
                            c.release(left);
                            c.release(right);
                            return .{ .reg = reg, .raises = left.raises or right.raises };
                        },
                        else => return null,
                    },
                    .and_op, .or_op => {
                        // The operands of the chain in written order (a
                        // balanced chain past 32 is the same chain), folded
                        // left to right: each runs on the lanes the ones
                        // before left undecided, as the row path evaluates
                        // them, holding one register however long the chain.
                        const base = c.flat_len;
                        defer c.flat_len = base;
                        if (!c.flatten(id, n.kind, 0)) return null;
                        const end = c.flat_len;
                        var acc = c.truth(c.flat[base], act) orelse return null;
                        for (base + 1..end) |at| {
                            const right_act = c.boolReg() orelse return null;
                            c.emit(.{ .code = if (n.kind == .and_op) .mask_not_false else .mask_not_true, .dst = right_act, .a = acc.reg, .act = act }) orelse return null;
                            const right = c.truth(c.flat[at], right_act) orelse return null;
                            c.freeBool(right_act);
                            c.emit(.{ .code = if (n.kind == .and_op) .and_op else .or_op, .dst = acc.reg, .a = acc.reg, .b = right.reg, .act = act }) orelse return null;
                            c.freeBool(right.reg);
                            acc.raises = acc.raises or right.raises;
                        }
                        return acc;
                    },
                    .not_op => {
                        const inner = c.truth(n.a, act) orelse return null;
                        c.emit(.{ .code = .not_op, .dst = inner.reg, .a = inner.reg, .act = act }) orelse return null;
                        return inner;
                    },
                    .test_op => {
                        switch (n.test_kind) {
                            .is_null, .is_not_null => {
                                const arg = c.node(n.a);
                                if (arg.kind == .row_constructor) return null;
                                if (kindOf(arg.ty) == null) return null;
                                var inner = c.value(n.a, act) orelse return null;
                                const a = c.materialize(&inner) orelse return null;
                                const reg = c.boolReg() orelse return null;
                                c.emit(.{ .code = if (n.test_kind == .is_null) .is_null else .is_not_null, .dst = reg, .a = a, .act = act }) orelse return null;
                                c.release(inner);
                                return .{ .reg = reg, .raises = inner.raises };
                            },
                            else => {
                                const inner = c.truth(n.a, act) orelse return null;
                                c.emit(.{ .code = .test_bool, .dst = inner.reg, .a = inner.reg, .act = act, .value = @intFromEnum(n.test_kind) }) orelse return null;
                                return inner;
                            },
                        }
                    },
                    .in_list => {
                        var subject = c.value(n.a, act) orelse return null;
                        if (!integralKind(subject.kind)) return null;
                        var count: usize = 0;
                        var item = n.b;
                        while (item != none) : (item = c.node(item).next) {
                            if (c.node(item).kind != .int_literal) return null;
                            count += 1;
                            if (count > 255) return null;
                        }
                        if (count == 0) return null;
                        if (subject.column != null and subject.reg == no_reg and count <= 16) {
                            const column = subject.column.?;
                            return c.narrowLeaf(.{ .column = column, .op = if (n.negated) .ne else .eq, .value = c.node(n.b).integer,
                                .nonnull = c.nonnullColumn(column), .list_head = n.b, .list_count = @intCast(count), .pool = c.pool }, act);
                        }
                        const a = c.materialize(&subject) orelse return null;
                        const reg = c.boolReg() orelse return null;
                        c.emit(.{ .code = .in_list, .dst = reg, .a = a, .act = act, .list_head = n.b, .list_count = @intCast(count), .value = @intFromBool(n.negated) }) orelse return null;
                        c.release(subject);
                        return .{ .reg = reg, .raises = subject.raises };
                    },
                    .in_subquery => {
                        // `x IN (SELECT ...)` / NOT IN over one integer column;
                        // the executor checks the block and loads the set.
                        if (n.op != .eq or c.node(n.a).kind == .row_constructor or n.integer < 0) return null;
                        if (c.program.set_count == max_sets) return null;
                        var subject = c.value(n.a, act) orelse return null;
                        // A raising subject would raise before the set is
                        // read, and the set's own errors come first: not here.
                        if (!integralKind(subject.kind) or subject.raises) return null;
                        const index = c.program.set_count;
                        c.program.set_preds[index] = .{ .node = id, .plan = @intCast(n.integer) };
                        c.program.set_count += 1;
                        const a = c.materialize(&subject) orelse return null;
                        const reg = c.boolReg() orelse return null;
                        c.emit(.{ .code = .in_set, .dst = reg, .a = a, .act = act, .value = @intCast(index), .list_count = @intFromBool(n.negated) }) orelse return null;
                        c.release(subject);
                        // The subquery may raise: conjuncts keep their order
                        // (no leaf runs first), so it runs where the row path
                        // runs it.
                        return .{ .reg = reg, .raises = true };
                    },
                    .between => {
                        if (n.symmetric) return null;
                        var subject = c.value(n.a, act) orelse return null;
                        var low = c.value(n.b, act) orelse return null;
                        var high = c.value(n.c, act) orelse return null;
                        if (integralKind(subject.kind) != integralKind(low.kind) or integralKind(subject.kind) != integralKind(high.kind) or subject.kind == .code) return null;
                        const a = c.materialize(&subject) orelse return null;
                        const lower = c.boolReg() orelse return null;
                        var first: Op = .{ .code = .compare, .dst = lower, .a = a, .act = act, .op = .ge };
                        if (low.literal) |k| first.value = k else first.b = c.materialize(&low) orelse return null;
                        c.emit(first) orelse return null;
                        const upper = c.boolReg() orelse return null;
                        var second: Op = .{ .code = .compare, .dst = upper, .a = a, .act = act, .op = .le };
                        if (high.literal) |k| second.value = k else second.b = c.materialize(&high) orelse return null;
                        c.emit(second) orelse return null;
                        // Both bounds are compared (no short-circuit): a plain AND.
                        c.emit(.{ .code = .and_op, .dst = lower, .a = lower, .b = upper, .act = act, .value = 1 }) orelse return null;
                        c.freeBool(upper);
                        if (n.negated) c.emit(.{ .code = .not_op, .dst = lower, .a = lower, .act = act }) orelse return null;
                        c.release(subject);
                        c.release(low);
                        c.release(high);
                        return .{ .reg = lower, .raises = subject.raises or low.raises or high.raises };
                    },
                    else => return null,
                }
            }
        };

        fn fits(range: Interval, bound: Interval) bool {
            return range.lo >= bound.lo and range.hi <= bound.hi;
        }

        /// The values a non-raising lane can hold. A range wholly outside the
        /// type means every evaluated lane raises: the type's range then.
        fn clamp(range: Interval, kind: Kind) Interval {
            const bound = kind_ranges[@intFromEnum(kind)];
            const lo = @max(range.lo, bound.lo);
            const hi = @min(range.hi, bound.hi);
            return if (lo > hi) bound else .{ .lo = lo, .hi = hi };
        }

        fn join(a: ?Interval, b: Interval) ?Interval {
            const left = a orelse return b;
            return .{ .lo = @min(left.lo, b.lo), .hi = @max(left.hi, b.hi) };
        }

        /// The top-level conjuncts of a WHERE tree, in evaluation order.
        fn conjuncts(pool: *const Ast.Pool, id: u16, out: []u16, count: *usize) bool {
            if (id == none) return true;
            const n = &pool.nodes[id];
            if (n.kind == .and_op) return conjuncts(pool, n.a, out, count) and conjuncts(pool, n.b, out, count);
            if (count.* == out.len) return false;
            out[count.*] = id;
            count.* += 1;
            return true;
        }

        /// Compiles WHERE, then each required aggregate's FILTER and argument,
        /// in the row path's evaluation order. Null: not admitted.
        /// WHERE into the program: simple-leaf conjuncts become offset-space
        /// leaves run before the program when no other conjunct can raise;
        /// returns the boolean register of the selected rows.
        fn compileWhere(c: *Compiler, where: u16) ?u8 {
            var parts: [256]u16 = undefined;
            var part_count: usize = 0;
            // Past 256 conjuncts: one part, its ANDs compiled as written, no
            // leaf run first.
            if (!conjuncts(c.pool, where, &parts, &part_count)) {
                parts[0] = where;
                part_count = 1;
            }
            var leaf_part: [256]bool = @splat(false);
            var leaf_total: usize = 0;
            for (parts[0..part_count], 0..) |id, index| {
                var one: [1]Leaf = undefined;
                var used: usize = 0;
                if (leaf_total < c.program.leaves.len and leafCompile(c.pool, id, c.table, &one, &used, c.session) and used == 1) {
                    leaf_part[index] = true;
                    leaf_total += 1;
                }
            }
            // Leaves run first when no other conjunct can raise. Otherwise every
            // conjunct keeps its place, so each runs on exactly the rows the row
            // path evaluates it for (its NOT FALSE prefix).
            var any_raise = false;
            var fact_raise = false;
            defer c.program.where_raises = any_raise;
            defer c.program.fact_where_raises = fact_raise;
            {
                var probe_program: Program = .{};
                var probe: Compiler = .{ .pool = c.pool, .table = c.table, .session = c.session, .program = &probe_program, .dim = c.dim };
                for (parts[0..part_count], leaf_part[0..part_count]) |id, leaf| {
                    if (leaf) continue;
                    const t = probe.truth(id, base_reg) orelse return null;
                    any_raise = any_raise or t.raises;
                    // A conjunct over fact columns alone may run before the join.
                    if (t.raises and !referencesDimension(c.pool, id, 0)) fact_raise = true;
                    probe.freeBool(t.reg);
                }
            }
            var selection: u8 = base_reg;
            if (!any_raise) {
                for (parts[0..part_count], leaf_part[0..part_count]) |id, leaf| {
                    if (!leaf) continue;
                    var one: [1]Leaf = undefined;
                    var used: usize = 0;
                    _ = leafCompile(c.pool, id, c.table, &one, &used, c.session);
                    c.program.leaves[c.program.leaf_count] = one[0];
                    c.program.leaf_count += 1;
                }
                // The rest run on the TRUE lanes so far: exact, as none can raise.
                for (parts[0..part_count], leaf_part[0..part_count]) |id, leaf| {
                    if (leaf) continue;
                    const t = c.truth(id, selection) orelse return null;
                    const next = c.boolReg() orelse return null;
                    c.emit(.{ .code = .mask_true, .dst = next, .a = t.reg, .act = selection }) orelse return null;
                    c.freeBool(t.reg);
                    c.freeBool(selection);
                    selection = next;
                }
            } else {
                var chain: u8 = base_reg;
                var all_true: u8 = no_reg;
                for (parts[0..part_count]) |id| {
                    const t = c.truth(id, chain) orelse return null;
                    if (all_true == no_reg) {
                        all_true = c.boolReg() orelse return null;
                        c.emit(.{ .code = .mask_true, .dst = all_true, .a = t.reg, .act = chain }) orelse return null;
                    } else {
                        c.emit(.{ .code = .mask_true, .dst = all_true, .a = t.reg, .act = all_true }) orelse return null;
                    }
                    const next = c.boolReg() orelse return null;
                    c.emit(.{ .code = .mask_not_false, .dst = next, .a = t.reg, .act = chain }) orelse return null;
                    c.freeBool(t.reg);
                    c.freeBool(chain);
                    chain = next;
                }
                c.freeBool(chain);
                selection = all_true;
            }
            return selection;
        }

        pub fn compileAggregates(program: *Program, pool: *const Ast.Pool, p: *const B.Plan, table: *const S.Table, session: ?*const Session, dimension_join: ?DimJoin) ?void {
            // Compiling charges no work (the row path's evaluation is what
            // the pipeline's per-slot charge stands in for).
            var quiet: Session = undefined;
            var c: Compiler = .{ .pool = pool, .table = table, .session = quietSession(session, &quiet), .program = program };
            if (dimension_join) |dimension| {
                compileDimension(&c, dimension) orelse return null;
                program.joined = true;
            }
            const selection = compileWhere(&c, p.where) orelse return null;
            // An inner join's row path may test fact-only conjuncts before the
            // probe: a conjunct that can raise keeps the row path.
            if (dimension_join) |dimension| if (dimension.inner and program.fact_where_raises) return null;
            // GROUP BY keys, in order, on the selected rows (the row path
            // evaluates every key of a row before its aggregates).
            if (p.key_count != 0) {
                if (p.key_count > program.keys.len or p.key_count > 32) return null;
                var domain: u128 = 1;
                var keys: [config.columns]Value = undefined;
                for (p.keys[0..p.key_count], 0..) |key, index| {
                    var v = c.value(key, selection) orelse return null;
                    const range = clamp(v.range, v.kind);
                    const radix: u128 = @intCast(range.hi - range.lo + 2);
                    domain = if (domain > (1 << 64) / radix) (1 << 64) else domain * radix;
                    const text_column = v.column orelse 0;
                    if (v.kind == .code) program.sort_groups = true;
                    const reg = c.materialize(&v) orelse return null;
                    program.keys[index] = .{ .kind = v.kind, .lo = @intCast(range.lo), .radix = @intCast(@min(radix, std.math.maxInt(u64))), .reg = reg, .column = text_column, .dim_column = v.dim_column };
                    keys[index] = v;
                }
                // Every key of a row is evaluated before its group is found.
                c.emit(.{ .code = .group_ids, .act = selection }) orelse return null;
                for (keys[0..p.key_count]) |v| c.release(v);
                program.domain = @intCast(@min(domain, std.math.maxInt(u64)));
                if (domain <= max_dense_groups) {
                    var stride: usize = 1;
                    var index = p.key_count;
                    while (index > 0) {
                        index -= 1;
                        program.keys[index].stride = @intCast(stride);
                        stride *= @intCast(program.keys[index].radix);
                    }
                }
                program.key_count = p.key_count;
            }
            // Grouped: the first full aggregate with an argument also counts
            // the group's rows (op `check`); otherwise a `group_count` op does.
            var rows_counted = false;
            // Aggregates, in order: FILTER, then the argument, then the add.
            for (p.aggs[0..p.agg_count], 0..) |agg, index| {
                if (!p.aggregate_required[index]) continue;
                if (agg.distinct or agg.indeterminate) return null;
                switch (agg.kind) {
                    .count, .count_star, .sum, .avg, .min, .max => {},
                    else => return null,
                }
                var act = selection;
                var filter_reg: u8 = no_reg;
                if (agg.filter != none) {
                    const t = c.truth(agg.filter, selection) orelse return null;
                    filter_reg = c.boolReg() orelse return null;
                    c.emit(.{ .code = .mask_true, .dst = filter_reg, .a = t.reg, .act = selection }) orelse return null;
                    c.freeBool(t.reg);
                    act = filter_reg;
                }
                var spec: AggSpec = .{ .kind = agg.kind, .int8_result = false, .date = false, .block_i64 = false };
                var arg_reg: u8 = no_reg;
                var arg: ?Value = null;
                // COUNT/SUM/AVG of a searched CASE with one arm whose other
                // value is 0 or NULL: evaluate WHEN on the aggregate's rows and
                // THEN only where it holds (as CASE does), then add THEN's
                // value where it holds. With ELSE 0 the other rows are inputs
                // that add nothing; with no ELSE (NULL) they are not inputs.
                var value_mask: u8 = no_reg;
                var argument = agg.arg;
                if (agg.kind == .count or agg.kind == .sum or agg.kind == .avg) if (maskedArm(pool, agg.arg)) |arm| {
                    const t = c.truth(arm.when, act) orelse return null;
                    const chosen = c.boolReg() orelse return null;
                    c.emit(.{ .code = .mask_true, .dst = chosen, .a = t.reg, .act = act }) orelse return null;
                    c.freeBool(t.reg);
                    argument = arm.then;
                    if (arm.zero_else) {
                        value_mask = chosen;
                    } else {
                        // CASE ... END without ELSE: a FILTER on the arm.
                        if (filter_reg != no_reg) c.freeBool(filter_reg);
                        filter_reg = chosen;
                        act = chosen;
                    }
                };
                if (agg.kind != .count_star) {
                    var v = c.value(argument, if (value_mask != no_reg) value_mask else act) orelse return null;
                    arg_reg = c.materialize(&v) orelse return null;
                    arg = v;
                    spec.date = v.kind == .date;
                    if (v.kind == .code and agg.kind != .count) return null;
                    if ((agg.kind == .sum or agg.kind == .avg) and spec.date) return null;
                    const magnitude: i128 = @intCast(@max(@abs(v.range.lo), @abs(v.range.hi)));
                    spec.block_i64 = magnitude * block_rows <= kind_ranges[2].hi;
                    const rows: i128 = @intCast(table.scan_high);
                    if (agg.kind == .sum and agg.ty == .int8) {
                        // The row path adds int8 results with an overflow check
                        // in scan order: admit only when no prefix can overflow.
                        if (rows * magnitude > kind_ranges[2].hi) return null;
                        spec.int8_result = true;
                    }
                    // Group totals are i64: every group's total must fit.
                    if (program.key_count != 0 and (agg.kind == .sum or agg.kind == .avg) and rows * magnitude > kind_ranges[2].hi) return null;
                    if ((agg.kind == .sum or agg.kind == .avg) and !value_module.integral(agg.arg_ty)) return null;
                }
                if (program.agg_count == program.aggs.len) return null;
                spec.full = program.key_count != 0 and filter_reg == no_reg;
                const counts_rows = spec.full and arg_reg != no_reg and !rows_counted;
                rows_counted = rows_counted or counts_rows;
                program.aggs[program.agg_count] = spec;
                program.agg_index[program.agg_count] = @intCast(index);
                c.emit(.{ .code = .accumulate, .a = arg_reg, .b = value_mask, .act = act, .value = @intCast(program.agg_count), .check = counts_rows }) orelse return null;
                program.agg_count += 1;
                if (arg) |v| c.release(v);
                if (filter_reg != no_reg) c.freeBool(filter_reg);
                if (value_mask != no_reg) c.freeBool(value_mask);
            }
            if (program.key_count != 0 and !rows_counted) c.emit(.{ .code = .group_count, .act = selection }) orelse return null;
            c.freeBool(selection);
        }

        /// Whether an expression reads a column of the joined dimension
        /// (relation 1). Children it does not visit only make the answer
        /// "no", which keeps the conservative path.
        fn referencesDimension(pool: *const Ast.Pool, id: u16, depth: usize) bool {
            if (id == none or depth > 64) return false;
            const n = &pool.nodes[id];
            if (n.kind == .column) return n.relation == 1;
            return referencesDimension(pool, n.a, depth + 1) or referencesDimension(pool, n.b, depth + 1) or
                referencesDimension(pool, n.c, depth + 1) or referencesDimension(pool, n.next, depth + 1);
        }

        const MaskedArm = struct { when: u16, then: u16, zero_else: bool };

        /// `CASE WHEN p THEN x ELSE 0 END` or `CASE WHEN p THEN x END`.
        fn maskedArm(pool: *const Ast.Pool, id: u16) ?MaskedArm {
            const n = &pool.nodes[id];
            if (n.kind != .case_expr or n.a != none or n.b == none) return null;
            const arm = &pool.nodes[n.b];
            if (arm.kind != .when_arm or arm.next != none) return null;
            if (n.c == none) return .{ .when = arm.a, .then = arm.b, .zero_else = false };
            const otherwise = &pool.nodes[n.c];
            if (otherwise.kind != .int_literal or otherwise.integer != 0) return null;
            // The ELSE 0 lanes must be integers of the CASE's type (not a
            // DATE or another type the row path would cast).
            if (!value_module.integral(n.ty)) return null;
            return .{ .when = arm.a, .then = arm.b, .zero_else = true };
        }

        /// WHERE and ORDER BY keys for a bounded top-K: every key of a row
        /// passing WHERE is evaluated as the row is read (the row path's
        /// top-K evaluates them once per row, in scan order).
        pub fn compileTopK(program: *Program, pool: *const Ast.Pool, where: u16, order: []const B.Key, table: *const S.Table, session: ?*const Session) ?void {
            if (order.len == 0 or order.len > program.keys.len or order.len > 32) return null;
            // Compiling charges no work (the row path's evaluation is what
            // the pipeline's per-slot charge stands in for).
            var quiet: Session = undefined;
            var c: Compiler = .{ .pool = pool, .table = table, .session = quietSession(session, &quiet), .program = program };
            const selection = compileWhere(&c, where) orelse return null;
            var keys: [config.columns]Value = undefined;
            for (order, 0..) |key, index| {
                var v = c.value(key.expr, selection) orelse return null;
                if (v.kind == .code) return null;
                const reg = c.materialize(&v) orelse return null;
                program.keys[index] = .{ .kind = v.kind, .lo = 0, .radix = 0, .reg = reg, .descending = key.descending,
                    .nulls_first = key.nulls_first orelse (config.nulls_first_ascending != key.descending) };
                keys[index] = v;
            }
            c.emit(.{ .code = .top_k, .act = selection }) orelse return null;
            for (keys[0..order.len]) |v| c.release(v);
            program.key_count = order.len;
            program.top = true;
            c.freeBool(selection);
        }

        /// WHERE alone: the selected slots are collected in scan order.
        pub fn compileFilter(program: *Program, pool: *const Ast.Pool, where: u16, table: *const S.Table, session: ?*const Session) ?void {
            if (where == none) return null;
            // Compiling charges no work (the row path's evaluation is what
            // the pipeline's per-slot charge stands in for).
            var quiet: Session = undefined;
            var c: Compiler = .{ .pool = pool, .table = table, .session = quietSession(session, &quiet), .program = program };
            const selection = compileWhere(&c, where) orelse return null;
            // Only leaves: the kernels' filter scan already declined; the
            // pipeline still runs them (with OR/CASE elsewhere it would not).
            c.emit(.{ .code = .collect, .act = selection }) orelse return null;
            program.collect = true;
            program.selection = selection;
        }

        /// A join stage's inner rows whose `column` equals the driving row's
        /// value `key` (item E): one narrow leaf, so presence filters skip
        /// blocks, and the rows collected in scan order.
        pub fn compileKeyFilter(program: *Program, pool: *const Ast.Pool, table: *const S.Table, column: u16, key: i64) ?void {
            if (column >= table.column_count) return null;
            var c: Compiler = .{ .pool = pool, .table = table, .session = null, .program = program };
            program.leaves[0] = .{ .column = column, .op = .eq, .value = key, .nonnull = c.nonnullColumn(column) };
            program.leaf_count = 1;
            c.emit(.{ .code = .collect, .act = base_reg }) orelse return null;
            program.collect = true;
            program.selection = base_reg;
        }

        /// The join to a dimension: `key` is the fact column equal to the
        /// dimension's primary key; an inner join drops facts with no row.
        pub const DimJoin = struct {
            table: *const S.Table,
            key: u16,
            inner: bool,
        };

        /// Emitted first: each lane's dimension slot (an inner join keeps only
        /// lanes with a row, before WHERE, as the row path joins first).
        fn compileDimension(c: *Compiler, dimension: DimJoin) ?void {
            c.dim = dimension.table;
            c.emit(.{ .code = .dim_probe, .column = dimension.key, .value = @intFromBool(dimension.inner) }) orelse return null;
        }

        // ---- interpreter --------------------------------------------------

        pub const Registers = struct {
            /// Gathered batch: the slots of lanes 0..count (ascending).
            slots: [block_rows]u32 = undefined,
            /// Dense group id of each lane (grouped programs).
            ids: [block_rows]u32 = undefined,
            /// Each lane's dimension key index (`span`: no key in range).
            dim_index: [block_rows]u32 = undefined,
            /// Lanes whose key has no dimension row (dim_probe).
            dim_absent: Mask = undefined,
            values: [max_values][block_rows]i64 align(64) = undefined,
            nulls: [max_values]Mask = undefined,
            truths: [max_bools]Mask = undefined,
            unknowns: [max_bools]Mask = undefined,
        };

        const Failure = struct { lane: usize = block_rows, err: Error = error.InternalError };

        inline fn countMask(count: usize) Mask {
            var mask: Mask = @splat(0);
            for (0..words) |w| {
                const start = w * 64;
                if (count >= start + 64) mask[w] = ~@as(u64, 0) else if (count > start) mask[w] = (@as(u64, 1) << @intCast(count - start)) - 1;
            }
            return mask;
        }

        fn liveWords(table: *const S.Table, start: usize, count: usize, dense: bool) Mask {
            var mask = countMask(count);
            if (dense) return mask;
            for (0..words) |w| {
                if (mask[w] == 0) continue;
                var bits: u64 = 0;
                const from = start + w * 64;
                const n: usize = @min(@as(usize, 64), count - w * 64);
                for (0..n) |i| bits |= @as(u64, @intFromBool(table.scan_live[from + i] != 0)) << @intCast(i);
                mask[w] &= bits;
            }
            return mask;
        }

        fn empty(mask: Mask) bool {
            for (mask) |w| if (w != 0) return false;
            return true;
        }

        fn popcount(mask: Mask) usize {
            var total: usize = 0;
            for (mask) |w| total += @popCount(w);
            return total;
        }

        fn firstLane(mask: Mask) usize {
            for (mask, 0..) |w, i| if (w != 0) return i * 64 + @ctz(w);
            return block_rows;
        }

        /// Records a raising lane: the lowest lane of the block wins, and for
        /// one lane the first operation in program order (the row path's
        /// evaluation order). The scalar function replays the row path's
        /// error for that lane exactly.
        fn fail(failure: *Failure, lane: usize, err_fn: anytype, args: anytype) void {
            if (lane >= failure.lane) return;
            failure.lane = lane;
            failure.err = if (@call(.auto, err_fn, args)) |_| error.InternalError else |err| err;
        }

        fn nullWords(table: *const S.Table, column: u16, start: usize, count: usize) Mask {
            var nulls: Mask = @splat(0);
            if (table.summary.columns[column].nonnull == table.summary.rows) return nulls;
            const bit = @as(u64, 1) << @intCast(column);
            for (0..count) |i| {
                if (table.scan_nonnull[start + i] & bit == 0) nulls[i / 64] |= @as(u64, 1) << @intCast(i % 64);
            }
            return nulls;
        }

        /// Key indexes of `count` lanes from narrow stored keys: the stored
        /// value plus `delta`, or `span` when that falls outside [0, span).
        fn keyIndexes(comptime T: type, stored: [*]const T, count: usize, delta: i64, span: u64, out: *[block_rows]u32) void {
            for (stored[0..count], out[0..count]) |value, *index| {
                const offset: u64 = @bitCast(@as(i64, value) +% delta);
                index.* = @intCast(if (offset < span) offset else span);
            }
        }

        fn loadColumn(table: *const S.Table, column: u16, start: usize, count: usize, out: *[block_rows]i64, nulls: *Mask) usize {
            const view = S.scanColumn(table, column);
            switch (view.width) {
                1 => for (view.bytes[start..][0..count], out[0..count]) |stored, *lane| {
                    lane.* = view.base +% @as(i64, stored);
                },
                2 => for (view.wide16()[start..][0..count], out[0..count]) |stored, *lane| {
                    lane.* = view.base +% @as(i64, stored);
                },
                4 => for (view.wide32()[start..][0..count], out[0..count]) |stored, *lane| {
                    lane.* = view.base +% @as(i64, stored);
                },
                else => @memcpy(out[0..count], view.raw()[start..][0..count]),
            }
            nulls.* = nullWords(table, column, start, count);
            return count * @as(usize, view.width);
        }

        fn gatherColumn(table: *const S.Table, column: u16, slots: []const u32, out: *[block_rows]i64, nulls: *Mask) usize {
            const view = S.scanColumn(table, column);
            switch (view.width) {
                1 => for (slots, out[0..slots.len]) |slot, *lane| {
                    lane.* = view.base +% @as(i64, view.bytes[slot]);
                },
                2 => for (slots, out[0..slots.len]) |slot, *lane| {
                    lane.* = view.base +% @as(i64, view.wide16()[slot]);
                },
                4 => for (slots, out[0..slots.len]) |slot, *lane| {
                    lane.* = view.base +% @as(i64, view.wide32()[slot]);
                },
                else => for (slots, out[0..slots.len]) |slot, *lane| {
                    lane.* = view.raw()[slot];
                },
            }
            nulls.* = @splat(0);
            if (table.summary.columns[column].nonnull != table.summary.rows) {
                const bit = @as(u64, 1) << @intCast(column);
                for (slots, 0..) |slot, i| {
                    if (table.scan_nonnull[slot] & bit == 0) nulls[i / 64] |= @as(u64, 1) << @intCast(i % 64);
                }
            }
            return slots.len * @as(usize, view.width);
        }

        /// A narrow comparison or list for gathered lanes, one slot at a time.
        fn narrowGathered(leaf: Leaf, pool: *const Ast.Pool, table: *const S.Table, slots: []const u32, act: Mask, truths: *Mask, unknowns: *Mask) void {
            truths.* = @splat(0);
            unknowns.* = @splat(0);
            const bit = @as(u64, 1) << @intCast(leaf.column);
            for (slots, 0..) |slot, i| {
                if (!laneBit(act, i)) continue;
                const mask = @as(u64, 1) << @intCast(i % 64);
                if (!leaf.nonnull and table.scan_nonnull[slot] & bit == 0) {
                    unknowns[i / 64] |= mask;
                    continue;
                }
                const x = S.scanValue(table, leaf.column, slot);
                const hit = if (leaf.list_count != 0) blk: {
                    var item = leaf.list_head;
                    var found = false;
                    for (0..leaf.list_count) |_| {
                        if (pool.nodes[item].integer == x) found = true;
                        item = pool.nodes[item].next;
                    }
                    break :blk found == (leaf.op == .eq);
                } else switch (leaf.op) {
                    .eq => x == leaf.value, .ne => x != leaf.value, .lt => x < leaf.value,
                    .le => x <= leaf.value, .gt => x > leaf.value, .ge => x >= leaf.value,
                    else => unreachable,
                };
                if (hit) truths[i / 64] |= mask;
            }
        }

        fn rangeError(kind: Kind) Error {
            return if (kind == .int2) error.NumericValueOutOfRange else error.IntegerOverflow;
        }

        fn scalarArithmetic(op: ast.Op, kind: Kind, left: i64, right: i64) Error!i64 {
            return expr.arithmetic(op, typeOf(kind), left, right);
        }

        fn scalarNeg(kind: Kind, value: i64) Error!i64 {
            const cell: V.Cell = .{ .integer = value };
            return (try Io.negate(&cell, typeOf(kind))).integer;
        }

        fn scalarCast(session: *const Session, value: i64, to: Kind) Error!i64 {
            const cell = try E.cast(.{ .integer = value }, .int8, typeOf(to), -1, session);
            return cell.integer;
        }

        /// Runs `program` over every slot of `table`; aggregates add into
        /// `results` (one per compiled aggregate).
        /// Clears the group arrays (MIN/MAX extremes start at their sentinels).
        pub fn resetGroups(program: *const Program, groups: *Groups) void {
            @memset(groups.rows, 0);
            @memset(groups.slots, 0);
            groups.used = 0;
            for (program.aggs[0..program.agg_count], 0..) |spec, index| {
                @memset(groups.counts[index], 0);
                @memset(groups.totals[index], switch (spec.kind) {
                    .min => std.math.maxInt(i64),
                    .max => std.math.minInt(i64),
                    else => 0,
                });
            }
        }

        /// Work: one unit per scanned slot (dead slots included), charged
        /// after a block runs and only up to where the row path would have
        /// stopped (a raising row, a LIMIT met), in scan order. The row path
        /// charges at least one unit per scanned slot, so the pipeline never
        /// charges more. Gathered batches defer the charge of their blocks
        /// until they run; a block that charges nothing still polls
        /// cancellation and timeouts.
        const Scan = struct {
            high: usize,
            first: usize = 0,
            started: bool = false,
            /// Slots charged and slots read, in scan order.
            charged: usize = 0,
            scanned: usize = 0,
            gathered: usize = 0,

            fn ordinal(scan: *const Scan, slot: usize) usize {
                return if (slot >= scan.first) slot - scan.first else slot + scan.high - scan.first;
            }

            fn chargeTo(scan: *Scan, session: *const Session, end: usize) Error!void {
                if (end <= scan.charged) return;
                try session.checkpoints(end - scan.charged);
                scan.charged = end;
            }

            /// Charges up to the slot where the scan stopped (`last_slot`).
            fn chargeStop(scan: *Scan, session: *const Session, groups: *const Groups) Error!void {
                try scan.chargeTo(session, scan.ordinal(groups.last_slot) + 1);
            }
        };

        /// The session without its execution control: constant folding in
        /// the narrow-leaf compiler must not charge work.
        fn quietSession(session: ?*const Session, quiet: *Session) ?*const Session {
            const active = session orelse return null;
            quiet.* = active.*;
            quiet.control = null;
            return quiet;
        }

        fn poll(session: *const Session) Error!void {
            if (session.control) |control| if (control.poll) |callback| try callback(control.context);
        }

        pub fn runAggregates(program: *const Program, pool: *const Ast.Pool, table: *const S.Table, session: *const Session,
            registers: *Registers, results: []AggResult, groups: *Groups, stats: *Stats) Error!void {
            const dense = table.summary.rows == @as(i64, @intCast(table.scan_high));
            var scan: Scan = .{ .high = table.row_high };
            // The row path's physical order: blocks from slot 0, or from a
            // synchronized scan's shared start (a multiple of 256) with wrap.
            var physical = S.PhysicalScan.init(table, program.synchronize);
            while (physical.next(table, block_rows)) |range| {
                if (groups.done) return;
                const start = range.start;
                const count: usize = range.end - range.start;
                if (!scan.started) {
                    scan.first = start;
                    scan.started = true;
                }
                const before = scan.scanned;
                scan.scanned += count;
                stats.blocks += 1;
                var selection = liveWords(table, start, count, dense);
                stats.rows += popcount(selection);
                // Narrow leaves: offset-space masks with the presence filter.
                for (program.leaves[0..program.leaf_count]) |leaf| {
                    for (0..words) |w| {
                        if (selection[w] == 0) continue;
                        const from = start + w * 64;
                        const n: usize = @min(@as(usize, 64), count - w * 64);
                        var rejected: usize = 0;
                        selection[w] &= leafMask(table, from, n, leaf, &rejected);
                        stats.leaf_rejected += rejected;
                        stats.column_bytes += n * @as(usize, S.scanColumn(table, leaf.column).width);
                    }
                }
                if (empty(selection)) {
                    stats.skipped_blocks += 1;
                    if (scan.gathered == 0) try scan.chargeTo(session, scan.scanned) else try poll(session);
                    continue;
                }
                const selected = popcount(selection);
                if (selected * 8 <= count) {
                    // Sparse: gather the slots; a full batch runs densely over
                    // the selected rows only, still in slot order.
                    if (scan.gathered + selected > block_rows) {
                        try flushGathered(program, pool, table, session, registers, &scan, before, results, groups, stats);
                        if (groups.done) return;
                    }
                    for (selection, 0..) |w, i| {
                        var bits = w;
                        while (bits != 0) {
                            registers.slots[scan.gathered] = @intCast(start + i * 64 + @ctz(bits));
                            scan.gathered += 1;
                            bits &= bits - 1;
                        }
                    }
                    // A collect with LIMIT: once the batch may reach it, run it
                    // now, so the scan stops where the row path's would.
                    if (program.collect and scan.gathered >= groups.limit - groups.out_count) {
                        try flushGathered(program, pool, table, session, registers, &scan, scan.scanned, results, groups, stats);
                        if (groups.done) return;
                    } else try poll(session);
                    continue;
                }
                // Earlier (gathered) slots first: errors keep slot order.
                try flushGathered(program, pool, table, session, registers, &scan, before, results, groups, stats);
                if (groups.done) return;
                registers.truths[base_reg] = selection;
                registers.unknowns[base_reg] = @splat(0);
                var failure: Failure = .{};
                execute(program, pool, table, session, registers, start, count, false, results, groups, &failure, stats);
                if (failure.lane < block_rows and !limitCut(program, registers, start, false, failure.lane, groups)) {
                    // The row path read up to the raising row.
                    try scan.chargeTo(session, scan.ordinal(start + failure.lane) + 1);
                    return failure.err;
                }
                if (groups.overflow) {
                    try scan.chargeStop(session, groups);
                    return error.WorkspaceCapacity;
                }
                if (groups.done) return scan.chargeStop(session, groups);
                try scan.chargeTo(session, scan.scanned);
            }
            try flushGathered(program, pool, table, session, registers, &scan, scan.scanned, results, groups, stats);
        }

        /// Runs the gathered batch, then charges the slots read so far up to
        /// `end` (or to where it stopped).
        fn flushGathered(program: *const Program, pool: *const Ast.Pool, table: *const S.Table, session: *const Session,
            registers: *Registers, scan: *Scan, end: usize, results: []AggResult, groups: *Groups, stats: *Stats) Error!void {
            if (scan.gathered == 0) return scan.chargeTo(session, end);
            const count = scan.gathered;
            scan.gathered = 0;
            stats.gathered_batches += 1;
            registers.truths[base_reg] = countMask(count);
            registers.unknowns[base_reg] = @splat(0);
            var failure: Failure = .{};
            execute(program, pool, table, session, registers, 0, count, true, results, groups, &failure, stats);
            if (failure.lane < block_rows and !limitCut(program, registers, 0, true, failure.lane, groups)) {
                try scan.chargeTo(session, scan.ordinal(registers.slots[failure.lane]) + 1);
                return failure.err;
            }
            if (groups.overflow) {
                try scan.chargeStop(session, groups);
                return error.WorkspaceCapacity;
            }
            if (groups.done) return scan.chargeStop(session, groups);
            try scan.chargeTo(session, end);
        }

        inline fn laneBit(mask: Mask, i: usize) bool {
            return (mask[i / 64] >> @intCast(i % 64)) & 1 != 0;
        }

        fn execute(program: *const Program, pool: *const Ast.Pool, table: *const S.Table, session: *const Session,
            r: *Registers, start: usize, count: usize, gather: bool, results: []AggResult, groups: *Groups, failure: *Failure, stats: *Stats) void {
            const full = countMask(count);
            stats.ops += program.len;
            for (program.ops[0..program.len]) |op| {
                const act = r.truths[op.act];
                switch (op.code) {
                    .load => stats.column_bytes += if (op.kind == .code) loadCodes(table, op.column, start, count, gather, r.slots[0..count], &r.values[op.dst], &r.nulls[op.dst])
                        else if (gather) gatherColumn(table, op.column, r.slots[0..count], &r.values[op.dst], &r.nulls[op.dst])
                        else loadColumn(table, op.column, start, count, &r.values[op.dst], &r.nulls[op.dst]),
                    .prefix_test => {
                        const index: usize = @intCast(op.value);
                        const pred = program.prefix_preds[index];
                        const prefixes = S.textPrefixes(table, op.column).?;
                        const value = groups.prefix_value[index];
                        const mask = groups.prefix_mask[index];
                        const exact = groups.prefix_exact[index];
                        const ordered = pred.op != .eq and pred.op != .like;
                        // Per lane, in one pass: the prefix is below / above
                        // the literal's (big-endian: byte order), or equal to
                        // it (under the LIKE mask). An exact order comparison
                        // reads one of the two.
                        const want_below = ordered and !(exact and (pred.op == .gt or pred.op == .le));
                        const want_above = ordered and !(exact and (pred.op == .lt or pred.op == .ge));
                        var nulls: Mask = undefined;
                        var equal: Mask = @splat(0);
                        var below: Mask = @splat(0);
                        var above: Mask = @splat(0);
                        if (gather) {
                            nulls = @splat(0);
                            const bit = @as(u64, 1) << @intCast(op.column);
                            for (r.slots[0..count], 0..) |slot, i| {
                                const prefix = prefixes[slot];
                                const at: u6 = @intCast(i % 64);
                                equal[i / 64] |= @as(u64, @intFromBool(prefix & mask == value)) << at;
                                below[i / 64] |= @as(u64, @intFromBool(prefix < value)) << at;
                                above[i / 64] |= @as(u64, @intFromBool(prefix > value)) << at;
                                if (table.scan_nonnull[slot] & bit == 0) nulls[i / 64] |= @as(u64, 1) << at;
                            }
                        } else {
                            var word: usize = 0;
                            while (word * 64 < count) : (word += 1) {
                                const n: usize = @min(@as(usize, 64), count - word * 64);
                                const lanes = prefixes[start + word * 64 ..][0..n];
                                var e: u64 = 0;
                                var l: u64 = 0;
                                var g: u64 = 0;
                                if (vector_words and n == 64) {
                                    const p: @Vector(64, u64) = lanes[0..64].*;
                                    const v: @Vector(64, u64) = @splat(value);
                                    if (!ordered) {
                                        const m: @Vector(64, u64) = @splat(mask);
                                        e = maskWord((p & m) == v);
                                    } else {
                                        if (want_below) l = maskWord(p < v);
                                        if (want_above) g = maskWord(p > v);
                                    }
                                } else if (!ordered) {
                                    for (lanes, 0..) |prefix, j| e |= @as(u64, @intFromBool(prefix & mask == value)) << @intCast(j);
                                } else if (want_below and want_above) {
                                    for (lanes, 0..) |prefix, j| {
                                        l |= @as(u64, @intFromBool(prefix < value)) << @intCast(j);
                                        g |= @as(u64, @intFromBool(prefix > value)) << @intCast(j);
                                    }
                                } else if (want_below) {
                                    for (lanes, 0..) |prefix, j| l |= @as(u64, @intFromBool(prefix < value)) << @intCast(j);
                                } else {
                                    for (lanes, 0..) |prefix, j| g |= @as(u64, @intFromBool(prefix > value)) << @intCast(j);
                                }
                                equal[word] = e;
                                below[word] = l;
                                above[word] = g;
                            }
                            nulls = nullWords(table, op.column, start, count);
                        }
                        stats.column_bytes += count * 8;
                        // A different prefix decides every comparison; an equal
                        // one decides only a literal shorter than 8 bytes (LIKE:
                        // a fixed part of at most 8), else the lane is a
                        // candidate the row path confirms.
                        var candidates: Mask = undefined;
                        for (0..words) |w| {
                            const same = if (ordered) ~below[w] & ~above[w] else equal[w];
                            const sure: u64 = switch (pred.op) {
                                .eq, .like => if (exact) same else 0,
                                .ne => below[w] | above[w],
                                .lt => below[w],
                                .le => if (exact) ~above[w] else below[w],
                                .gt => above[w],
                                .ge => if (exact) ~below[w] else above[w],
                            };
                            const maybe: u64 = if (exact) 0 else same;
                            const live = ~nulls[w] & act[w];
                            r.truths[op.dst][w] = (sure | maybe) & live;
                            r.unknowns[op.dst][w] = nulls[w] & act[w];
                            candidates[w] = maybe & live;
                        }
                        if (!exact) confirmPrefix(pred, pool, table, session, groups.source, r, start, gather, op.dst, &candidates, failure);
                    },
                    .in_set => {
                        const index: usize = @intCast(op.value);
                        const lanes = r.values[op.a][0..count];
                        const value_nulls = r.nulls[op.a];
                        if (!empty(act) and groups.set_form[index] == .unloaded) {
                            // The row path runs the subquery at the first row
                            // that evaluates the IN: this lane.
                            groups.set_loader.?(groups.set_context, index, groups) catch |err| {
                                groups.set_form[index] = .failed;
                                groups.set_error[index] = @intFromError(err);
                            };
                        }
                        const form = groups.set_form[index];
                        if (form == .failed or form == .unloaded) {
                            if (form == .failed and !empty(act)) fail(failure, firstLane(act), storedError, .{groups.set_error[index]});
                            r.truths[op.dst] = @splat(0);
                            r.unknowns[op.dst] = @splat(0);
                        } else {
                            var hits: Mask = @splat(0);
                            var probe: Mask = undefined;
                            for (0..words) |w| probe[w] = act[w] & ~value_nulls[w];
                            switch (form) {
                                .bits => {
                                    // Branch-free: the word index is clamped and
                                    // the bit masked by the range test.
                                    const bits = groups.set_bits[index];
                                    const low = groups.set_low[index];
                                    const span = groups.set_span[index];
                                    const last: u64 = bits.len - 1;
                                    var word: usize = 0;
                                    while (word * 64 < count) : (word += 1) {
                                        const n: usize = @min(@as(usize, 64), count - word * 64);
                                        var t: u64 = 0;
                                        if (vector_words and n == 64) {
                                            const x: @Vector(64, i64) = lanes[word * 64 ..][0..64].*;
                                            const d: @Vector(64, u64) = @bitCast(x -% @as(@Vector(64, i64), @splat(low)));
                                            const six: @Vector(64, u6) = @splat(6);
                                            const clamped = @min(d >> six, @as(@Vector(64, u64), @splat(last)));
                                            var picked: [64]u8 = undefined;
                                            const at: [64]u64 = clamped;
                                            const shifts: [64]u64 = d & @as(@Vector(64, u64), @splat(63));
                                            for (&picked, at, shifts) |*p, i, sh| p.* = @intCast((bits[@intCast(i)] >> @intCast(sh)) & 1);
                                            const one: @Vector(64, u8) = picked;
                                            t = maskWord(one != @as(@Vector(64, u8), @splat(0))) & maskWord(d < @as(@Vector(64, u64), @splat(span)));
                                        } else for (lanes[word * 64 ..][0..n], 0..) |x, j| {
                                            const d: u64 = @bitCast(x -% low);
                                            const bit = (bits[@intCast(@min(d >> 6, last))] >> @intCast(d & 63)) & @intFromBool(d < span);
                                            t |= bit << @intCast(j);
                                        }
                                        hits[word] = t;
                                    }
                                },
                                .hash => {
                                    const slots = groups.set_keys[index];
                                    const shift = groups.set_shift[index];
                                    const marker = groups.set_low[index];
                                    const mask = slots.len - 1;
                                    for (0..words) |w| {
                                        var bits = probe[w];
                                        while (bits != 0) {
                                            const i = w * 64 + @ctz(bits);
                                            bits &= bits - 1;
                                            const x = lanes[i];
                                            var at = setSlot(x, shift);
                                            const found = while (true) : (at = (at + 1) & mask) {
                                                const k = slots[at];
                                                if (k == marker) break false;
                                                if (k == x) break true;
                                            };
                                            if (found) hits[w] |= @as(u64, 1) << @intCast(i % 64);
                                        }
                                    }
                                },
                                .keys => {
                                    const keys = groups.set_keys[index];
                                    for (0..words) |w| {
                                        var bits = probe[w];
                                        while (bits != 0) {
                                            const i = w * 64 + @ctz(bits);
                                            bits &= bits - 1;
                                            if (setKeyFound(keys, lanes[i])) hits[w] |= @as(u64, 1) << @intCast(i % 64);
                                        }
                                    }
                                },
                                .handles => {
                                    const handles = groups.set_handles[index];
                                    for (0..words) |w| {
                                        var bits = probe[w];
                                        while (bits != 0) {
                                            const i = w * 64 + @ctz(bits);
                                            bits &= bits - 1;
                                            if (setHandleFound(groups.set_cells, handles, lanes[i])) hits[w] |= @as(u64, 1) << @intCast(i % 64);
                                        }
                                    }
                                },
                                else => unreachable,
                            }
                            // The row path: no row is FALSE (TRUE for NOT IN)
                            // whatever the value; else a NULL value is NULL;
                            // a match is TRUE (FALSE); no match is NULL when a
                            // row is NULL, else FALSE (TRUE).
                            const negated = op.list_count != 0;
                            for (0..words) |w| {
                                if (groups.set_empty[index]) {
                                    r.truths[op.dst][w] = if (negated) act[w] else 0;
                                    r.unknowns[op.dst][w] = 0;
                                    continue;
                                }
                                const matched = hits[w] & probe[w];
                                const unknown = act[w] & (value_nulls[w] | (if (groups.set_has_null[index]) ~matched else 0));
                                r.truths[op.dst][w] = if (negated) act[w] & ~matched & ~unknown else matched;
                                r.unknowns[op.dst][w] = unknown;
                            }
                        }
                    },
                    .code_truth => {
                        const view = S.textCodes(table, op.column).?;
                        const states = groups.code_states[@intCast(op.value)];
                        const null_state = states[states.len - 1];
                        var codes: [block_rows]u16 = undefined;
                        var nulls: Mask = undefined;
                        if (gather) {
                            for (r.slots[0..count], codes[0..count]) |slot, *code| code.* = view.codes[slot];
                            nulls = @splat(0);
                            const bit = @as(u64, 1) << @intCast(op.column);
                            for (r.slots[0..count], 0..) |slot, i| {
                                if (table.scan_nonnull[slot] & bit == 0) nulls[i / 64] |= @as(u64, 1) << @intCast(i % 64);
                            }
                        } else {
                            @memcpy(codes[0..count], view.codes[start..][0..count]);
                            nulls = nullWords(table, op.column, start, count);
                        }
                        stats.column_bytes += count * 2;
                        var truths: Mask = @splat(0);
                        var unknowns: Mask = @splat(0);
                        var raising: Mask = @splat(0);
                        // One TRUE entry: a code compare. Otherwise branch-free, one
                        // word at a time: a NULL lane's code is 0 and takes the NULL
                        // entry's state below.
                        const single = groups.code_single[@intCast(op.value)];
                        var word: usize = 0;
                        if (single >= 0) {
                            const k: u16 = @intCast(single);
                            while (word * 64 < count) : (word += 1) {
                                const n: usize = @min(@as(usize, 64), count - word * 64);
                                var t: u64 = 0;
                                for (codes[word * 64 ..][0..n], 0..) |code, j| t |= @as(u64, @intFromBool(code == k)) << @intCast(j);
                                truths[word] = t;
                            }
                        } else if (groups.code_plain[@intCast(op.value)]) {
                            // No entry is UNKNOWN or raises: TRUE bits, one word
                            // read per lane.
                            const true_bits = groups.code_true[@intCast(op.value)];
                            while (word * 64 < count) : (word += 1) {
                                const n: usize = @min(@as(usize, 64), count - word * 64);
                                var t: u64 = 0;
                                for (codes[word * 64 ..][0..n], 0..) |code, j| t |= ((true_bits[code >> 6] >> @intCast(code & 63)) & 1) << @intCast(j);
                                truths[word] = t;
                            }
                        } else while (word * 64 < count) : (word += 1) {
                            const n: usize = @min(@as(usize, 64), count - word * 64);
                            var t: u64 = 0;
                            var u: u64 = 0;
                            var x: u64 = 0;
                            for (codes[word * 64 ..][0..n], 0..) |code, j| {
                                const state = states[code];
                                const shift: u6 = @intCast(j);
                                t |= @as(u64, @intFromBool(state == 1)) << shift;
                                u |= @as(u64, @intFromBool(state == 2)) << shift;
                                x |= @as(u64, @intFromBool(state == 3)) << shift;
                            }
                            truths[word] = t;
                            unknowns[word] = u;
                            raising[word] = x;
                        }
                        for (0..words) |w| {
                            const n = nulls[w];
                            truths[w] = (truths[w] & ~n) | (if (null_state == 1) n else 0);
                            unknowns[w] = (unknowns[w] & ~n) | (if (null_state == 2) n else 0);
                            raising[w] = (raising[w] & ~n) | (if (null_state == 3) n else 0);
                        }
                        for (0..words) |w| {
                            r.truths[op.dst][w] = truths[w] & act[w];
                            r.unknowns[op.dst][w] = unknowns[w] & act[w];
                            raising[w] &= act[w];
                        }
                        if (!empty(raising)) {
                            const lane = firstLane(raising);
                            const errors = groups.code_errors[@intCast(op.value)];
                            const code: usize = if (laneBit(nulls, lane)) states.len - 1 else codes[lane];
                            fail(failure, lane, storedError, .{errors[code]});
                        }
                    },
                    .constant => {
                        @memset(r.values[op.dst][0..count], op.value);
                        r.nulls[op.dst] = @splat(0);
                    },
                    .null_constant => {
                        @memset(r.values[op.dst][0..count], 0);
                        r.nulls[op.dst] = full;
                    },
                    .arith => if (op.a_column) {
                        stats.column_bytes += columnImmediate(op, table, start, count, gather, r);
                    } else arithmetic(op, r, count, act, failure),
                    .neg => {
                        const a = &r.values[op.a];
                        if (op.check) {
                            const bound = kind_ranges[@intFromEnum(op.kind)];
                            for (0..count) |i| {
                                const x = a[i];
                                const bad = x == std.math.minInt(i64) or -x < bound.lo or -x > bound.hi;
                                if (bad and laneBit(act, i) and !laneBit(r.nulls[op.a], i)) {
                                    fail(failure, i, scalarNeg, .{ op.kind, x });
                                    break;
                                }
                            }
                        }
                        const nulls = r.nulls[op.a];
                        for (a[0..count], r.values[op.dst][0..count]) |x, *z| z.* = 0 -% x;
                        r.nulls[op.dst] = nulls;
                    },
                    .cast => {
                        const a = &r.values[op.a];
                        const bound = kind_ranges[@intFromEnum(op.kind)];
                        for (0..count) |i| {
                            if ((a[i] < bound.lo or a[i] > bound.hi) and laneBit(act, i) and !laneBit(r.nulls[op.a], i)) {
                                fail(failure, i, scalarCast, .{ session, a[i], op.kind });
                                break;
                            }
                        }
                        if (op.dst != op.a) {
                            @memcpy(r.values[op.dst][0..count], a[0..count]);
                            r.nulls[op.dst] = r.nulls[op.a];
                        }
                    },
                    .compare => {
                        var hits: Mask = @splat(0);
                        const b_nulls: Mask = if (op.b == no_reg) @splat(0) else r.nulls[op.b];
                        if (op.b == no_reg) compareImmediate(op.op, &r.values[op.a], op.value, count, &hits) else compareLanes(op.op, &r.values[op.a], &r.values[op.b], count, &hits);
                        for (0..words) |w| {
                            const unknown = (r.nulls[op.a][w] | b_nulls[w]) & act[w];
                            r.truths[op.dst][w] = hits[w] & act[w] & ~unknown;
                            r.unknowns[op.dst][w] = unknown;
                        }
                    },
                    .narrow => if (gather) {
                        narrowGathered(program.narrow[@intCast(op.value)], pool, table, r.slots[0..count], act, &r.truths[op.dst], &r.unknowns[op.dst]);
                        stats.column_bytes += count * @as(usize, S.scanColumn(table, program.narrow[@intCast(op.value)].column).width);
                    } else {
                        const leaf = program.narrow[@intCast(op.value)];
                        const nulls = if (leaf.nonnull) @as(Mask, @splat(0)) else nullWords(table, leaf.column, start, count);
                        const width: usize = S.scanColumn(table, leaf.column).width;
                        for (0..words) |w| {
                            r.unknowns[op.dst][w] = act[w] & nulls[w];
                            if (act[w] == 0) {
                                r.truths[op.dst][w] = 0;
                                continue;
                            }
                            const n: usize = @min(@as(usize, 64), count - w * 64);
                            var rejected: usize = 0;
                            r.truths[op.dst][w] = act[w] & leafMask(table, start + w * 64, n, leaf, &rejected);
                            stats.leaf_rejected += rejected;
                            stats.column_bytes += n * width;
                        }
                    },
                    .is_null, .is_not_null => {
                        for (0..words) |w| {
                            const n = r.nulls[op.a][w];
                            r.truths[op.dst][w] = act[w] & (if (op.code == .is_null) n else ~n);
                            r.unknowns[op.dst][w] = 0;
                        }
                    },
                    .test_bool => {
                        const kind: ast.Test = @enumFromInt(op.value);
                        for (0..words) |w| {
                            const t = r.truths[op.a][w];
                            const u = r.unknowns[op.a][w];
                            const f = act[w] & ~t & ~u;
                            r.truths[op.dst][w] = act[w] & switch (kind) {
                                .is_true => t, .is_not_true => ~t,
                                .is_false => f, .is_not_false => ~f,
                                .is_unknown => u, .is_not_unknown => ~u,
                                else => unreachable,
                            };
                            r.unknowns[op.dst][w] = 0;
                        }
                    },
                    .bool_constant => {
                        for (0..words) |w| {
                            r.truths[op.dst][w] = if (op.value == 1) act[w] else 0;
                            r.unknowns[op.dst][w] = if (op.value == 2) act[w] else 0;
                        }
                    },
                    .in_list => {
                        var hits: Mask = @splat(0);
                        var item = op.list_head;
                        for (0..op.list_count) |_| {
                            var one: Mask = @splat(0);
                            compareImmediate(.eq, &r.values[op.a], pool.nodes[item].integer, count, &one);
                            for (0..words) |w| hits[w] |= one[w];
                            item = pool.nodes[item].next;
                        }
                        for (0..words) |w| {
                            const unknown = r.nulls[op.a][w] & act[w];
                            const matched = hits[w] & act[w] & ~unknown;
                            r.truths[op.dst][w] = if (op.value == 0) matched else act[w] & ~unknown & ~matched;
                            r.unknowns[op.dst][w] = unknown;
                        }
                    },
                    .and_op, .or_op => {
                        for (0..words) |w| {
                            const lt = r.truths[op.a][w];
                            const lu = r.unknowns[op.a][w];
                            const rt = r.truths[op.b][w];
                            const ru = r.unknowns[op.b][w];
                            const lf = act[w] & ~lt & ~lu;
                            if (op.code == .and_op) {
                                // The right side ran where the left is not FALSE
                                // (value 1: both sides ran everywhere).
                                const right_act = if (op.value == 1) act[w] else act[w] & (lt | lu);
                                const rf = right_act & ~rt & ~ru;
                                const t = lt & rt & right_act;
                                const f = lf | rf;
                                r.truths[op.dst][w] = t;
                                r.unknowns[op.dst][w] = act[w] & ~t & ~f;
                            } else {
                                const right_act = act[w] & ~lt;
                                const rf = right_act & ~rt & ~ru;
                                const t = (lt & act[w]) | (rt & right_act);
                                const f = lf & rf;
                                r.truths[op.dst][w] = t;
                                r.unknowns[op.dst][w] = act[w] & ~t & ~f;
                            }
                        }
                    },
                    .not_op => {
                        for (0..words) |w| {
                            const t = r.truths[op.a][w];
                            const u = r.unknowns[op.a][w];
                            r.truths[op.dst][w] = act[w] & ~t & ~u;
                            r.unknowns[op.dst][w] = act[w] & u;
                        }
                    },
                    .mask_true => for (0..words) |w| {
                        r.truths[op.dst][w] = act[w] & r.truths[op.a][w];
                        r.unknowns[op.dst][w] = 0;
                    },
                    .mask_not_false => for (0..words) |w| {
                        r.truths[op.dst][w] = act[w] & (r.truths[op.a][w] | r.unknowns[op.a][w]);
                        r.unknowns[op.dst][w] = 0;
                    },
                    .mask_not_true => for (0..words) |w| {
                        r.truths[op.dst][w] = act[w] & ~r.truths[op.a][w];
                        r.unknowns[op.dst][w] = 0;
                    },
                    .mask_null => for (0..words) |w| {
                        r.truths[op.dst][w] = act[w] & r.nulls[op.a][w];
                        r.unknowns[op.dst][w] = 0;
                    },
                    .mask_copy => for (0..words) |w| {
                        r.truths[op.dst][w] = r.truths[op.a][w];
                        r.unknowns[op.dst][w] = 0;
                    },
                    .copy => {
                        // b == no_reg: the immediate `value`.
                        const out = &r.values[op.dst];
                        if (op.b == no_reg) {
                            blendImmediate(out, op.value, act, count);
                            for (0..words) |w| r.nulls[op.dst][w] &= ~act[w];
                        } else {
                            blendLanes(out, &r.values[op.a], act, count);
                            for (0..words) |w| r.nulls[op.dst][w] = (r.nulls[op.dst][w] & ~act[w]) | (r.nulls[op.a][w] & act[w]);
                        }
                    },
                    .set_null => for (0..words) |w| {
                        r.nulls[op.dst][w] |= act[w];
                    },
                    .nullif => {
                        var equal: Mask = @splat(0);
                        compareLanes(.eq, &r.values[op.a], &r.values[op.b], count, &equal);
                        const a_nulls = r.nulls[op.a];
                        const b_nulls = r.nulls[op.b];
                        if (op.dst != op.a) @memcpy(r.values[op.dst][0..count], r.values[op.a][0..count]);
                        for (0..words) |w| r.nulls[op.dst][w] = a_nulls[w] | (equal[w] & ~a_nulls[w] & ~b_nulls[w]);
                    },
                    .accumulate => {
                        // A block that already raised fails the statement;
                        // its raising lanes hold no value to add.
                        if (failure.lane < block_rows) continue;
                        if (program.key_count != 0) accumulateGroups(program, op, r, count, act, groups) else accumulate(program, op, r, count, act, results);
                    },
                    .group_ids => if (program.hashed) {
                        // A block that raised fails the statement: its lanes
                        // may hold garbage keys, which must not make groups.
                        if (failure.lane < block_rows) continue;
                        probeGroups(program, r, act, groups, failure);
                    } else denseIds(program, r, count, groups),
                    .collect => {
                        if (failure.lane < block_rows) continue;
                        collectLanes(r, start, gather, act, groups);
                    },
                    .dim_probe => {
                        const span: u64 = groups.dim_present.len - 1;
                        const low = groups.dim_low;
                        var key_nulls: Mask = undefined;
                        const view = S.scanColumn(table, op.column);
                        if (!gather and view.width < 8) {
                            // The key index straight from the narrow stored
                            // values: stored + (base - low), out of range at span.
                            const delta = view.base -% low;
                            switch (view.width) {
                                1 => keyIndexes(u8, view.bytes + start, count, delta, span, &r.dim_index),
                                2 => keyIndexes(u16, view.wide16() + start, count, delta, span, &r.dim_index),
                                else => keyIndexes(u32, view.wide32() + start, count, delta, span, &r.dim_index),
                            }
                            key_nulls = nullWords(table, op.column, start, count);
                            stats.column_bytes += count * @as(usize, view.width);
                        } else {
                            var keys: [block_rows]i64 = undefined;
                            stats.column_bytes += if (gather) gatherColumn(table, op.column, r.slots[0..count], &keys, &key_nulls)
                                else loadColumn(table, op.column, start, count, &keys, &key_nulls);
                            for (keys[0..count], r.dim_index[0..count]) |key, *index| {
                                const offset: u64 = @bitCast(key -% low);
                                index.* = @intCast(if (offset < span) offset else span);
                            }
                        }
                        // A NULL key names no row.
                        for (0..words) |w| {
                            var bits = key_nulls[w] & countMask(count)[w];
                            while (bits != 0) {
                                r.dim_index[w * 64 + @ctz(bits)] = @intCast(span);
                                bits &= bits - 1;
                            }
                        }
                        // Which lanes' keys have a row: an inner join keeps only
                        // those; attributes without NULLs read their NULLs here.
                        const present = groups.dim_present;
                        var found: Mask = @splat(0);
                        var word: usize = 0;
                        while (word * 64 < count) : (word += 1) {
                            const n: usize = @min(@as(usize, 64), count - word * 64);
                            if (vector_words and n == 64) {
                                found[word] = maskWord(gatherBytes(present, r.dim_index[word * 64 ..][0..64]) != @as(@Vector(64, u8), @splat(0)));
                            } else for (r.dim_index[word * 64 ..][0..n], 0..) |index, j| found[word] |= @as(u64, present[index]) << @intCast(j);
                        }
                        for (0..words) |w| r.dim_absent[w] = ~found[w] & full[w];
                        if (op.value == 1) {
                            for (0..words) |w| r.truths[base_reg][w] &= found[w];
                        }
                    },
                    .dim_truth => {
                        const index: usize = @intCast(op.value);
                        const states = groups.dim_states[index];
                        var trues: Mask = @splat(0);
                        var unknowns: Mask = @splat(0);
                        var raising: Mask = @splat(0);
                        if (vector_words and count == block_rows) {
                            for (0..words) |w| {
                                const v = gatherBytes(states, r.dim_index[w * 64 ..][0..64]);
                                trues[w] = maskWord(v == @as(@Vector(64, u8), @splat(1)));
                                if (!groups.dim_plain[index]) {
                                    unknowns[w] = maskWord(v == @as(@Vector(64, u8), @splat(2)));
                                    raising[w] = maskWord(v == @as(@Vector(64, u8), @splat(3)));
                                }
                            }
                        } else if (groups.dim_plain[index]) {
                            for (r.dim_index[0..count], 0..) |entry, i| trues[i / 64] |= @as(u64, states[entry]) << @intCast(i % 64);
                        } else for (r.dim_index[0..count], 0..) |entry, i| {
                            const state = states[entry];
                            const at: u6 = @intCast(i % 64);
                            trues[i / 64] |= @as(u64, @intFromBool(state == 1)) << at;
                            unknowns[i / 64] |= @as(u64, @intFromBool(state == 2)) << at;
                            raising[i / 64] |= @as(u64, @intFromBool(state == 3)) << at;
                        }
                        stats.column_bytes += count;
                        for (0..words) |w| {
                            r.truths[op.dst][w] = trues[w] & act[w];
                            r.unknowns[op.dst][w] = unknowns[w] & act[w];
                            raising[w] &= act[w];
                        }
                        if (!empty(raising)) {
                            const lane = firstLane(raising);
                            fail(failure, lane, storedError, .{groups.dim_errors[index][r.dim_index[lane]]});
                        }
                    },
                    .dim_load => {
                        if (groups.dim_skip >> @intCast(op.column) & 1 != 0) continue;
                        const values = groups.dim_values[op.column];
                        const flags = groups.dim_nulls[op.column];
                        const indexes = r.dim_index[0..count];
                        for (indexes, r.values[op.dst][0..count]) |index, *z| z.* = values[index];
                        if (groups.dim_null_free[op.column]) {
                            r.nulls[op.dst] = r.dim_absent;
                        } else {
                            var nulls: Mask = @splat(0);
                            if (vector_words and count == block_rows) {
                                for (0..words) |w| nulls[w] = maskWord(gatherBytes(flags, r.dim_index[w * 64 ..][0..64]) != @as(@Vector(64, u8), @splat(0)));
                            } else for (indexes, 0..) |index, i| nulls[i / 64] |= @as(u64, flags[index]) << @intCast(i % 64);
                            r.nulls[op.dst] = nulls;
                        }
                        stats.column_bytes += count * @sizeOf(i64);
                    },
                    .top_k => {
                        if (failure.lane < block_rows) continue;
                        offerLanes(program, r, start, count, gather, act, groups);
                    },
                    .group_count => {
                        if (failure.lane < block_rows) continue;
                        if (popcount(act) == count) {
                            for (r.ids[0..count]) |id| groups.rows[id] += 1;
                        } else {
                            for (0..words) |w| {
                                var bits = act[w];
                                while (bits != 0) {
                                    groups.rows[r.ids[w * 64 + @ctz(bits)]] += 1;
                                    bits &= bits - 1;
                                }
                            }
                        }
                    },
                }
            }
        }

        /// `column op k` into `op.dst`, reading the column at its stored
        /// width (or by slot for a gathered batch). Returns the bytes read.
        fn columnImmediate(op: Op, table: *const S.Table, start: usize, count: usize, gather: bool, r: *Registers) usize {
            const view = S.scanColumn(table, op.column);
            const out = r.values[op.dst][0..count];
            const k = op.value;
            const shift: ?u6 = if (op.op == .mul and k > 0 and k & (k - 1) == 0) @intCast(@ctz(k)) else null;
            if (gather) {
                const slots = r.slots[0..count];
                for (slots, out) |slot, *z| {
                    const x = S.scanValue(table, op.column, slot);
                    z.* = switch (op.op) {
                        .add => x +% k,
                        .sub => x -% k,
                        else => x *% k,
                    };
                }
                r.nulls[op.dst] = @splat(0);
                if (table.summary.columns[op.column].nonnull != table.summary.rows) {
                    const bit = @as(u64, 1) << @intCast(op.column);
                    for (slots, 0..) |slot, i| {
                        if (table.scan_nonnull[slot] & bit == 0) r.nulls[op.dst][i / 64] |= @as(u64, 1) << @intCast(i % 64);
                    }
                }
                return count * @as(usize, view.width);
            }
            switch (view.width) {
                inline 1, 2, 4 => |width| {
                    const stored = switch (width) {
                        1 => view.bytes[start..][0..count],
                        2 => view.wide16()[start..][0..count],
                        else => view.wide32()[start..][0..count],
                    };
                    const base = view.base;
                    switch (op.op) {
                        .add => for (stored, out) |x, *z| {
                            z.* = (base +% @as(i64, x)) +% k;
                        },
                        .sub => for (stored, out) |x, *z| {
                            z.* = (base +% @as(i64, x)) -% k;
                        },
                        else => if (shift) |bits| {
                            for (stored, out) |x, *z| z.* = (base +% @as(i64, x)) << bits;
                        } else for (stored, out) |x, *z| {
                            z.* = (base +% @as(i64, x)) *% k;
                        },
                    }
                },
                else => {
                    const raw = view.raw()[start..][0..count];
                    switch (op.op) {
                        .add => for (raw, out) |x, *z| {
                            z.* = x +% k;
                        },
                        .sub => for (raw, out) |x, *z| {
                            z.* = x -% k;
                        },
                        else => for (raw, out) |x, *z| {
                            z.* = x *% k;
                        },
                    }
                },
            }
            r.nulls[op.dst] = nullWords(table, op.column, start, count);
            return count * @as(usize, view.width);
        }

        fn arithmetic(op: Op, r: *Registers, count: usize, act: Mask, failure: *Failure) void {
            const a = &r.values[op.a];
            const immediate = op.b == no_reg;
            var nulls: Mask = r.nulls[op.a];
            if (!immediate) {
                for (0..words) |w| nulls[w] |= r.nulls[op.b][w];
            }
            const out = &r.values[op.dst];
            if (!op.check) {
                // Proven: no lane can overflow, leave its range or divide by zero.
                if (immediate) {
                    const k = op.value;
                    switch (op.op) {
                        .add => for (a[0..count], out[0..count]) |x, *z| {
                            z.* = x +% k;
                        },
                        .sub => for (a[0..count], out[0..count]) |x, *z| {
                            z.* = x -% k;
                        },
                        // A power of two is a shift (i64 lanes have no SIMD multiply
                        // on most x86 targets); the product wraps the same way.
                        .mul => if (k > 0 and k & (k - 1) == 0) {
                            const shift: u6 = @intCast(@ctz(k));
                            for (a[0..count], out[0..count]) |x, *z| z.* = x << shift;
                        } else for (a[0..count], out[0..count]) |x, *z| {
                            z.* = x *% k;
                        },
                        // k is a non-zero literal; lanes outside the hull (NULL
                        // slots) may hold the minimum, so -1 never divides.
                        .div => if (k == -1) {
                            for (a[0..count], out[0..count]) |x, *z| z.* = 0 -% x;
                        } else if (op.magic31) {
                            // Lanes outside the interval (unselected) get garbage, never read.
                            const magic: Magic = .{ .multiplier = op.magic_multiplier, .shift = @intCast(op.magic_shift) };
                            for (a[0..count], out[0..count]) |x, *z| z.* = divide31(x, magic);
                        } else if (op.magic) {
                            const magic: Magic = .{ .multiplier = op.magic_multiplier, .shift = @intCast(op.magic_shift) };
                            for (a[0..count], out[0..count]) |x, *z| z.* = divideMagic(x, k, magic);
                        } else for (a[0..count], out[0..count]) |x, *z| {
                            z.* = @divTrunc(x, k);
                        },
                        .mod => if (k == -1) {
                            @memset(out[0..count], 0);
                        } else if (op.magic31) {
                            const magic: Magic = .{ .multiplier = op.magic_multiplier, .shift = @intCast(op.magic_shift) };
                            for (a[0..count], out[0..count]) |x, *z| z.* = x -% divide31(x, magic) *% k;
                        } else if (op.magic) {
                            const magic: Magic = .{ .multiplier = op.magic_multiplier, .shift = @intCast(op.magic_shift) };
                            for (a[0..count], out[0..count]) |x, *z| z.* = x -% divideMagic(x, k, magic) *% k;
                        } else for (a[0..count], out[0..count]) |x, *z| {
                            z.* = @rem(x, k);
                        },
                        else => unreachable,
                    }
                } else {
                    const b = &r.values[op.b];
                    switch (op.op) {
                        .add => for (a[0..count], b[0..count], out[0..count]) |x, y, *z| {
                            z.* = x +% y;
                        },
                        .sub => for (a[0..count], b[0..count], out[0..count]) |x, y, *z| {
                            z.* = x -% y;
                        },
                        .mul => for (a[0..count], b[0..count], out[0..count]) |x, y, *z| {
                            z.* = x *% y;
                        },
                        // Proven divisors for valid lanes; NULL lanes may hold 0 or -1.
                        .div => for (a[0..count], b[0..count], out[0..count]) |x, y, *z| {
                            z.* = if (y == 0) 0 else if (y == -1) 0 -% x else @divTrunc(x, y);
                        },
                        .mod => for (a[0..count], b[0..count], out[0..count]) |x, y, *z| {
                            z.* = if (y == 0 or y == -1) 0 else @rem(x, y);
                        },
                        else => unreachable,
                    }
                }
                r.nulls[op.dst] = nulls;
                return;
            }
            // `out` may alias `a`: the first raising lane keeps its operands
            // for the scalar replay.
            var first_lane: usize = block_rows;
            var first_x: i64 = 0;
            var first_y: i64 = 0;
            const bound = kind_ranges[@intFromEnum(op.kind)];
            for (0..count) |i| {
                const x = a[i];
                const y = if (immediate) op.value else r.values[op.b][i];
                var ok = true;
                const z: i64 = switch (op.op) {
                    .add => blk: {
                        const s = @addWithOverflow(x, y);
                        ok = s[1] == 0;
                        break :blk s[0];
                    },
                    .sub => blk: {
                        const s = @subWithOverflow(x, y);
                        ok = s[1] == 0;
                        break :blk s[0];
                    },
                    .mul => blk: {
                        const s = @mulWithOverflow(x, y);
                        ok = s[1] == 0;
                        break :blk s[0];
                    },
                    .div => blk: {
                        if (y == 0) {
                            ok = false;
                            break :blk 0;
                        }
                        if (y == -1) {
                            if (x == std.math.minInt(i64)) {
                                ok = false;
                                break :blk 0;
                            }
                            break :blk -x;
                        }
                        break :blk @divTrunc(x, y);
                    },
                    .mod => blk: {
                        if (y == 0) {
                            ok = false;
                            break :blk 0;
                        }
                        if (y == -1) break :blk 0;
                        break :blk @rem(x, y);
                    },
                    else => unreachable,
                };
                if (ok and (z < bound.lo or z > bound.hi)) ok = false;
                if (!ok and first_lane == block_rows and laneBit(act, i) and !laneBit(nulls, i)) {
                    first_lane = i;
                    first_x = x;
                    first_y = y;
                }
                out[i] = z;
            }
            if (first_lane < block_rows) fail(failure, first_lane, scalarArithmetic, .{ op.op, op.kind, first_x, first_y });
            r.nulls[op.dst] = nulls;
        }

        fn accumulate(program: *const Program, op: Op, r: *const Registers, count: usize, act: Mask, results: []AggResult) void {
            const index: usize = @intCast(op.value);
            const spec = program.aggs[index];
            const out = &results[index];
            if (op.a == no_reg) {
                out.count += @intCast(popcount(act));
                return;
            }
            var present: Mask = undefined;
            var inputs: usize = undefined;
            if (op.b == no_reg) {
                for (0..words) |w| present[w] = act[w] & ~r.nulls[op.a][w];
                inputs = popcount(present);
            } else {
                // ELSE 0: every lane of `act` is an input; only the value
                // mask's non-NULL lanes add.
                var null_inputs: Mask = undefined;
                for (0..words) |w| {
                    present[w] = r.truths[op.b][w] & ~r.nulls[op.a][w];
                    null_inputs[w] = r.truths[op.b][w] & r.nulls[op.a][w];
                }
                inputs = popcount(act) - popcount(null_inputs);
            }
            out.count += @intCast(inputs);
            const n = popcount(present);
            if (n == 0) return;
            const a = &r.values[op.a];
            switch (spec.kind) {
                .count => {},
                .sum, .avg => {
                    const all = n == count;
                    var total: i128 = 0;
                    if (spec.block_i64) {
                        var partial: i64 = 0;
                        if (all) {
                            for (a[0..count]) |x| partial +%= x;
                        } else {
                            for (0..words) |w| {
                                var bits = present[w];
                                while (bits != 0) {
                                    partial +%= a[w * 64 + @ctz(bits)];
                                    bits &= bits - 1;
                                }
                            }
                        }
                        total = partial;
                    } else if (all) {
                        for (a[0..count]) |x| total += x;
                    } else {
                        for (0..words) |w| {
                            var bits = present[w];
                            while (bits != 0) {
                                total += a[w * 64 + @ctz(bits)];
                                bits &= bits - 1;
                            }
                        }
                    }
                    if (spec.int8_result) out.integer += @intCast(total) else out.wide += total;
                },
                .min, .max => {
                    var best: i64 = if (out.has_value) out.value else (if (spec.kind == .min) std.math.maxInt(i64) else std.math.minInt(i64));
                    if (n == count) {
                        if (spec.kind == .min) {
                            for (a[0..count]) |x| best = @min(best, x);
                        } else {
                            for (a[0..count]) |x| best = @max(best, x);
                        }
                    } else {
                        for (0..words) |w| {
                            var bits = present[w];
                            while (bits != 0) {
                                const x = a[w * 64 + @ctz(bits)];
                                best = if (spec.kind == .min) @min(best, x) else @max(best, x);
                                bits &= bits - 1;
                            }
                        }
                    }
                    out.value = best;
                    out.has_value = true;
                },
                else => unreachable,
            }
        }

        /// Dense ids: digit 0 is NULL, digit d >= 1 is `lo + d - 1`, summed by
        /// stride. Lanes outside the selection get garbage ids nothing reads.
        fn denseIds(program: *const Program, r: *Registers, count: usize, groups: *const Groups) void {
            const ids = r.ids[0..count];
            for (program.keys[0..program.key_count], 0..) |key, k| {
                if (groups.dim_digit_keys >> @intCast(k) & 1 != 0) {
                    // The digit by the lane's key (NULL and no row: 0).
                    const digits = groups.dim_digits[k];
                    const stride: u32 = key.stride;
                    if (k == 0) {
                        for (r.dim_index[0..count], ids) |entry, *id| id.* = digits[entry] *% stride;
                    } else {
                        for (r.dim_index[0..count], ids) |entry, *id| id.* +%= digits[entry] *% stride;
                    }
                    continue;
                }
                const a = r.values[key.reg][0..count];
                const shift: i64 = key.lo -% 1;
                const stride: u32 = key.stride;
                if (k == 0 and stride == 1) {
                    for (a, ids) |x, *id| id.* = @truncate(@as(u64, @bitCast(x -% shift)));
                } else if (k == 0) {
                    for (a, ids) |x, *id| id.* = @as(u32, @truncate(@as(u64, @bitCast(x -% shift)))) *% stride;
                } else {
                    for (a, ids) |x, *id| id.* +%= @as(u32, @truncate(@as(u64, @bitCast(x -% shift)))) *% stride;
                }
                for (0..words) |w| {
                    var bits = r.nulls[key.reg][w] & countMask(count)[w];
                    while (bits != 0) {
                        const i = w * 64 + @ctz(bits);
                        ids[i] -%= @as(u32, @truncate(@as(u64, @bitCast(a[i] -% shift)))) *% stride;
                        bits &= bits - 1;
                    }
                }
            }
        }

        /// Sort order of a candidate lane against heap entry `e`: < 0 sorts
        /// before it. Slot order breaks ties (the row path's stable order).
        fn compareLane(program: *const Program, r: *const Registers, lane: usize, slot: u32, groups: *const Groups, e: usize) i8 {
            for (program.keys[0..program.key_count], 0..) |key, k| {
                const lane_null = laneBit(r.nulls[key.reg], lane);
                const entry_null = groups.key_nulls[e] >> @intCast(k) & 1 != 0;
                if (lane_null or entry_null) {
                    if (lane_null and entry_null) continue;
                    return if (lane_null == key.nulls_first) -1 else 1;
                }
                const x = r.values[key.reg][lane];
                const y = groups.key_values[k][e];
                if (x != y) return if ((x < y) != key.descending) -1 else 1;
            }
            return if (slot < groups.heap_slots[e]) -1 else if (slot > groups.heap_slots[e]) 1 else 0;
        }

        fn compareEntries(program: *const Program, groups: *const Groups, a: usize, b: usize) i8 {
            for (program.keys[0..program.key_count], 0..) |key, k| {
                const a_null = groups.key_nulls[a] >> @intCast(k) & 1 != 0;
                const b_null = groups.key_nulls[b] >> @intCast(k) & 1 != 0;
                if (a_null or b_null) {
                    if (a_null and b_null) continue;
                    return if (a_null == key.nulls_first) -1 else 1;
                }
                const x = groups.key_values[k][a];
                const y = groups.key_values[k][b];
                if (x != y) return if ((x < y) != key.descending) -1 else 1;
            }
            const sa = groups.heap_slots[a];
            const sb = groups.heap_slots[b];
            return if (sa < sb) -1 else if (sa > sb) 1 else 0;
        }

        fn swapEntries(program: *const Program, groups: *Groups, a: usize, b: usize) void {
            for (0..program.key_count) |k| std.mem.swap(i64, &groups.key_values[k][a], &groups.key_values[k][b]);
            std.mem.swap(u32, &groups.key_nulls[a], &groups.key_nulls[b]);
            std.mem.swap(u32, &groups.heap_slots[a], &groups.heap_slots[b]);
        }

        /// Restores the max-heap below `at` among the first `size` entries.
        fn siftDown(program: *const Program, groups: *Groups, at: usize, size: usize) void {
            var i = at;
            while (true) {
                const left = 2 * i + 1;
                if (left >= size) return;
                var child = left;
                if (left + 1 < size and compareEntries(program, groups, left + 1, left) > 0) child = left + 1;
                if (compareEntries(program, groups, child, i) <= 0) return;
                swapEntries(program, groups, child, i);
                i = child;
            }
        }

        fn storeLane(program: *const Program, r: *const Registers, lane: usize, slot: u32, groups: *Groups, e: usize) void {
            var nulls: u32 = 0;
            for (program.keys[0..program.key_count], 0..) |key, k| {
                if (laneBit(r.nulls[key.reg], lane)) {
                    nulls |= @as(u32, 1) << @intCast(k);
                    groups.key_values[k][e] = 0;
                } else groups.key_values[k][e] = r.values[key.reg][lane];
            }
            groups.key_nulls[e] = nulls;
            groups.heap_slots[e] = slot;
        }

        /// The lanes of `act`, in slot order, until `limit`.
        fn collectLanes(r: *const Registers, start: usize, gather: bool, act: Mask, groups: *Groups) void {
            for (0..words) |w| {
                var bits = act[w];
                while (bits != 0) {
                    const lane = w * 64 + @ctz(bits);
                    bits &= bits - 1;
                    if (groups.out_count == groups.limit) {
                        groups.done = true;
                        return;
                    }
                    const slot: u32 = if (gather) r.slots[lane] else @intCast(start + lane);
                    if (groups.out_count == groups.out.len) {
                        groups.overflow = true;
                        groups.done = true;
                        groups.last_slot = slot;
                        return;
                    }
                    groups.out[groups.out_count] = slot;
                    groups.out_count += 1;
                    groups.last_slot = slot;
                }
            }
            if (groups.out_count == groups.limit) groups.done = true;
        }

        /// A raising block of a plain SELECT with LIMIT: the row path stops
        /// reading once LIMIT rows passed, so the error counts only when
        /// fewer than that passed before the raising lane. Returns whether
        /// the error is past the cut (those rows are then collected).
        fn limitCut(program: *const Program, r: *const Registers, start: usize, gather: bool, lane: usize, groups: *Groups) bool {
            if (!program.collect) return false;
            const selection = r.truths[program.selection];
            var before: Mask = undefined;
            for (0..words) |w| {
                const from = w * 64;
                before[w] = if (lane >= from + 64) selection[w] else if (lane > from) selection[w] & ((@as(u64, 1) << @intCast(lane - from)) - 1) else 0;
            }
            if (groups.out_count + popcount(before) < groups.limit) return false;
            collectLanes(r, start, gather, before, groups);
            groups.done = true;
            return true;
        }

        /// Each selected lane, in slot order, enters the heap while it has
        /// room, then only when it sorts before the worst kept entry.
        fn offerLanes(program: *const Program, r: *const Registers, start: usize, count: usize, gather: bool, act: Mask, groups: *Groups) void {
            var candidates = act;
            if (groups.used == groups.limit and groups.limit != 0) {
                // A full heap: only lanes whose first key sorts before or with
                // the root's can enter. The root only improves while the block
                // is offered, so this superset is checked exactly per lane.
                const key = program.keys[0];
                const nulls = r.nulls[key.reg];
                if (groups.key_nulls[0] & 1 == 0) {
                    var hits: Mask = @splat(0);
                    compareImmediate(if (key.descending) .ge else .le, &r.values[key.reg], groups.key_values[0][0], count, &hits);
                    for (0..words) |w| candidates[w] = act[w] & ((hits[w] & ~nulls[w]) | (if (key.nulls_first) nulls[w] else 0));
                } else if (key.nulls_first) {
                    // The root's key is NULL and NULLs sort first: only NULLs tie it.
                    for (0..words) |w| candidates[w] = act[w] & nulls[w];
                }
            }
            for (0..words) |w| {
                var bits = candidates[w];
                while (bits != 0) {
                    const lane = w * 64 + @ctz(bits);
                    bits &= bits - 1;
                    const slot: u32 = if (gather) r.slots[lane] else @intCast(start + lane);
                    if (groups.used < groups.limit) {
                        var i = groups.used;
                        storeLane(program, r, lane, slot, groups, i);
                        groups.used += 1;
                        while (i > 0) {
                            const parent = (i - 1) / 2;
                            if (compareEntries(program, groups, i, parent) <= 0) break;
                            swapEntries(program, groups, i, parent);
                            i = parent;
                        }
                    } else if (compareLane(program, r, lane, slot, groups, 0) < 0) {
                        storeLane(program, r, lane, slot, groups, 0);
                        siftDown(program, groups, 0, groups.used);
                    }
                }
            }
        }

        /// The kept entries in output order (heap sort of the max-heap).
        pub fn sortHeap(program: *const Program, groups: *Groups) void {
            var size = groups.used;
            while (size > 1) {
                size -= 1;
                swapEntries(program, groups, 0, size);
                siftDown(program, groups, 0, size);
            }
        }

        /// Resolves each prefix predicate's literal: a comparison decides
        /// exactly on the zero-padded prefix below 8 bytes; `LIKE 'fixed%'`
        /// matches its first bytes exactly up to 8; past that, lanes whose
        /// prefix equals the literal's are candidates the row path confirms.
        /// Null when a LIKE pattern is not of that form (the statement keeps
        /// its path).
        pub fn prefixTables(program: *const Program, source: []const u8, pool: *const Ast.Pool, session: ?*const Session, groups: *Groups) ?void {
            var quiet: Session = undefined;
            const active = quietSession(session, &quiet) orelse &value_module.default_session;
            groups.source = source;
            for (program.prefix_preds[0..program.prefix_count], 0..) |pred, index| {
                const ctx: E.Context = .{ .source = source, .pool = pool, .session = active };
                // A long literal's bytes are read here and not kept.
                const text = E.literalValue(&ctx, pool.nodes[pred.literal].text) catch return null;
                const bytes = text.slice();
                var fixed = bytes;
                const like = pred.op == .like;
                if (like) {
                    // Only `fixed%`: no other wildcard, no backslash (the default
                    // escape), the one `%` last.
                    if (bytes.len == 0 or bytes[bytes.len - 1] != '%') return null;
                    fixed = bytes[0 .. bytes.len - 1];
                    for (fixed) |b| if (b == '%' or b == '_' or b == '\\') return null;
                    if (fixed.len == 0) return null;
                }
                const k: usize = @min(fixed.len, 8);
                groups.prefix_value[index] = S.textPrefix(fixed[0..k]);
                if (like) {
                    groups.prefix_mask[index] = if (k == 8) ~@as(u64, 0) else ~(~@as(u64, 0) >> @intCast(8 * k));
                    groups.prefix_exact[index] = fixed.len <= 8;
                } else {
                    groups.prefix_mask[index] = ~@as(u64, 0);
                    groups.prefix_exact[index] = fixed.len < 8;
                }
            }
        }

        /// Whether sorted `keys` hold `x` (lower bound, branch-light).
        fn setKeyFound(keys: []const i64, x: i64) bool {
            var base: usize = 0;
            var len = keys.len;
            while (len > 1) {
                const half = len / 2;
                if (keys[base + half] <= x) base += half;
                len -= half;
            }
            return keys.len != 0 and keys[base] == x;
        }

        /// Whether the rows at `handles` (sorted by their integer first
        /// cell, no NULL) hold `x`.
        fn setHandleFound(cells: [*]const V.Cell, handles: []const u32, x: i64) bool {
            var base: usize = 0;
            var len = handles.len;
            while (len > 1) {
                const half = len / 2;
                if (cells[handles[base + half]].integer <= x) base += half;
                len -= half;
            }
            return handles.len != 0 and cells[handles[base]].integer == x;
        }

        /// Sorts an IN set's values (no charge: the row path's hash build
        /// charges a unit per row, more than nothing).
        pub fn sortSetKeys(keys: []i64) void {
            std.sort.pdq(i64, keys, {}, std.sort.asc(i64));
        }

        /// Sorts row handles by their integer first cell.
        pub fn sortSetHandles(cells: [*]const V.Cell, handles: []u32) void {
            const Order = struct {
                fn less(base: [*]const V.Cell, a: u32, b: u32) bool {
                    return base[a].integer < base[b].integer;
                }
            };
            std.sort.pdq(u32, handles, cells, Order.less);
        }

        fn storedError(code: u16) Error!void {
            return @errorCast(@errorFromInt(code));
        }

        /// A dictionary column's codes for the lanes (by slot when gathered).
        fn loadCodes(table: *const S.Table, column: u16, start: usize, count: usize, gather: bool, slots: []const u32, out: *[block_rows]i64, nulls: *Mask) usize {
            const view = S.textCodes(table, column).?;
            if (gather) {
                for (slots, out[0..count]) |slot, *lane| lane.* = view.codes[slot];
                nulls.* = @splat(0);
                const bit = @as(u64, 1) << @intCast(column);
                for (slots, 0..) |slot, i| {
                    if (table.scan_nonnull[slot] & bit == 0) nulls[i / 64] |= @as(u64, 1) << @intCast(i % 64);
                }
            } else {
                for (view.codes[start..][0..count], out[0..count]) |code, *lane| lane.* = code;
                nulls.* = nullWords(table, column, start, count);
            }
            return count * 2;
        }

        /// Fills each code predicate's states: every dictionary entry, and a
        /// NULL value, evaluated once by the row path's evaluator with the
        /// row holding that text (work-free: it stands in for per-row work the
        /// row path charges, and the dictionary has at most rows / 8 entries).
        /// Null when a dictionary is gone (the statement keeps its path).
        pub fn codeTables(program: *const Program, source: []const u8, pool: *const Ast.Pool, table: *const S.Table, session: ?*const Session,
            groups: *Groups, bytes: []u8) ?usize {
            var quiet: Session = undefined;
            const active = quietSession(session, &quiet) orelse &value_module.default_session;
            var used: usize = 0;
            for (program.code_preds[0..program.code_count], 0..) |pred, index| {
                const view = S.textCodes(table, pred.column) orelse return null;
                const entries = view.count + 1;
                // u16 errors first (2-byte aligned), then the states.
                used = (used + 1) & ~@as(usize, 1);
                if (used + entries * 3 > bytes.len) return null;
                const errors: [*]u16 = @ptrCast(@alignCast(bytes.ptr + used));
                used += entries * 2;
                const states = bytes[used..][0..entries];
                used += entries;
                var row: E.Row = @splat(.null_value);
                // Literals decode from the statement text.
                var ctx: E.Context = .{ .source = source, .pool = pool, .session = active, .row = &row };
                for (0..entries) |code| {
                    row[pred.column] = if (code < view.count) (E.textCell(view.text(code)) catch return null) else .null_value;
                    errors[code] = 0;
                    if (E.truth(&ctx, pred.node)) |truth| {
                        states[code] = if (truth) |value| @intFromBool(value) else 2;
                    } else |err| {
                        states[code] = 3;
                        errors[code] = @intFromError(err);
                    }
                }
                groups.code_states[index] = states;
                groups.code_errors[index] = errors[0..entries];
                var single: i32 = -1;
                var others = true;
                for (states[0 .. entries - 1], 0..) |state, code| {
                    if (state == 1 and single == -1) {
                        single = @intCast(code);
                    } else if (state != 0) others = false;
                }
                groups.code_single[index] = if (others and states[entries - 1] != 3) single else -1;
                // TRUE bits by entry, 8-byte aligned after the states.
                used = (used + 7) & ~@as(usize, 7);
                const words_needed = (entries + 63) / 64;
                if (used + words_needed * 8 > bytes.len) return null;
                const true_bits: [*]u64 = @ptrCast(@alignCast(bytes.ptr + used));
                used += words_needed * 8;
                @memset(true_bits[0..words_needed], 0);
                var plain = true;
                for (states[0 .. entries - 1], 0..) |state, code| {
                    if (state == 1) true_bits[code / 64] |= @as(u64, 1) << @intCast(code % 64);
                    if (state >= 2) plain = false;
                }
                groups.code_true[index] = true_bits[0..words_needed];
                groups.code_plain[index] = plain;
            }
            return used;
        }

        /// The dimension predicates' states for key entry `entry`, from the
        /// dimension row `row` (null: the NULL-extended row). Evaluated
        /// without charging work (the row path evaluates them per row).
        pub fn dimTruth(program: *const Program, source: []const u8, pool: *const Ast.Pool, session: ?*const Session,
            row: ?[*]const V.Cell, entry: usize, groups: *Groups) void {
            var quiet: Session = undefined;
            const active = quietSession(session, &quiet) orelse &value_module.default_session;
            var ctx: E.Context = .{ .source = source, .pool = pool, .session = active };
            ctx.tuple[1] = row;
            for (program.dim_preds[0..program.dim_pred_count], 0..) |node, index| {
                const states: [*]u8 = @constCast(groups.dim_states[index].ptr);
                const errors: [*]u16 = @constCast(groups.dim_errors[index].ptr);
                errors[entry] = 0;
                if (E.truth(&ctx, node)) |truth| {
                    states[entry] = if (truth) |value| @intFromBool(value) else 2;
                } else |err| {
                    states[entry] = 3;
                    errors[entry] = @intFromError(err);
                }
            }
        }

        /// Candidate lanes of a prefix test: the predicate on the slot's
        /// committed row (the projection's source), by the row path.
        fn confirmPrefix(pred: PrefixPredicate, pool: *const Ast.Pool, table: *const S.Table, session: *const Session, source: []const u8,
            r: *Registers, start: usize, gather: bool, reg: u8, candidates: *const Mask, failure: *Failure) void {
            var quiet: Session = undefined;
            const active = quietSession(session, &quiet).?;
            var row_scratch: S.VersionRowScratch = undefined;
            for (0..words) |w| {
                var bits = candidates[w];
                while (bits != 0) {
                    const lane = w * 64 + @ctz(bits);
                    bits &= bits - 1;
                    const slot: usize = if (gather) r.slots[lane] else start + lane;
                    const version = S.visible(table, slot) orelse {
                        r.truths[reg][w] &= ~(@as(u64, 1) << @intCast(lane % 64));
                        continue;
                    };
                    const cells = S.borrowVersionRow(table, version, &row_scratch);
                    var ctx: E.Context = .{ .source = source, .pool = pool, .session = active, .row = @ptrCast(cells) };
                    const truth = E.truth(&ctx, pred.node) catch |err| {
                        fail(failure, lane, storedError, .{@intFromError(err)});
                        continue;
                    };
                    const holds = if (pred.flip) truth == false else truth == true;
                    if (!holds) r.truths[reg][w] &= ~(@as(u64, 1) << @intCast(lane % 64));
                }
            }
        }

        fn internalError() Error!void {
            return error.InternalError;
        }

        /// Hashed ids: each selected lane finds or inserts its key tuple. The
        /// caller sized the table for every group the scan can make.
        fn probeGroups(program: *const Program, r: *Registers, act: Mask, groups: *Groups, failure: *Failure) void {
            const keys = program.keys[0..program.key_count];
            const mask = groups.slots.len - 1;
            for (0..words) |w| {
                var bits = act[w];
                while (bits != 0) {
                    const i = w * 64 + @ctz(bits);
                    bits &= bits - 1;
                    var h: u64 = 0x243f6a8885a308d3;
                    var nulls: u32 = 0;
                    for (keys, 0..) |key, k| {
                        const x: u64 = if (laneBit(r.nulls[key.reg], i)) blk: {
                            nulls |= @as(u32, 1) << @intCast(k);
                            break :blk 0x9e3779b97f4a7c15;
                        } else @bitCast(r.values[key.reg][i]);
                        h = (h ^ x) *% 0xff51afd7ed558ccd;
                        h ^= h >> 32;
                    }
                    var slot: usize = @intCast(h & mask);
                    while (true) {
                        const found = groups.slots[slot];
                        if (found == 0) {
                            if (groups.used == program.groups) {
                                fail(failure, i, internalError, .{});
                                return;
                            }
                            const g = groups.used;
                            groups.used += 1;
                            for (keys, 0..) |key, k| groups.key_values[k][g] = if (nulls >> @intCast(k) & 1 != 0) 0 else r.values[key.reg][i];
                            groups.key_nulls[g] = nulls;
                            groups.slots[slot] = @intCast(g + 1);
                            r.ids[i] = @intCast(g);
                            break;
                        }
                        const g = found - 1;
                        if (groups.key_nulls[g] == nulls) {
                            var equal = true;
                            for (keys, 0..) |key, k| {
                                if (nulls >> @intCast(k) & 1 == 0 and groups.key_values[k][g] != r.values[key.reg][i]) {
                                    equal = false;
                                    break;
                                }
                            }
                            if (equal) {
                                r.ids[i] = g;
                                break;
                            }
                        }
                        slot = (slot + 1) & mask;
                    }
                }
            }
        }

        /// Grouped aggregates: each selected lane adds into its group's slot
        /// (ids were computed for the whole block first: two passes). A full
        /// aggregate counts its NULL inputs only; `op.check` also counts rows.
        fn accumulateGroups(program: *const Program, op: Op, r: *const Registers, count: usize, act: Mask, groups: *const Groups) void {
            const index: usize = @intCast(op.value);
            const spec = program.aggs[index];
            const counts = groups.counts[index];
            const totals = groups.totals[index];
            const ids = r.ids[0..count];
            if (op.a == no_reg) {
                // COUNT(*): a full one is the group's rows.
                if (spec.full) return;
                countLanes(counts, ids, act, count);
                return;
            }
            var nulls: Mask = undefined;
            var present: Mask = undefined;
            // The lanes that add: the value mask's (ELSE 0) or the aggregate's.
            const adds = if (op.b == no_reg) act else r.truths[op.b];
            for (0..words) |w| {
                nulls[w] = adds[w] & r.nulls[op.a][w];
                present[w] = adds[w] & ~r.nulls[op.a][w];
            }
            const a = &r.values[op.a];
            const all = popcount(present) == count;
            if (op.check and all and spec.kind != .count) {
                // Every lane selected and present: rows and the value in one pass.
                const rows = groups.rows;
                switch (spec.kind) {
                    .sum, .avg => for (ids, a[0..count]) |id, x| {
                        rows[id] += 1;
                        totals[id] +%= x;
                    },
                    .min => for (ids, a[0..count]) |id, x| {
                        rows[id] += 1;
                        totals[id] = @min(totals[id], x);
                    },
                    .max => for (ids, a[0..count]) |id, x| {
                        rows[id] += 1;
                        totals[id] = @max(totals[id], x);
                    },
                    else => unreachable,
                }
                return;
            }
            if (op.check and spec.kind != .count and op.b == no_reg and empty(nulls)) {
                // A selection without NULL inputs: rows and the value in one
                // pass over the selected lanes.
                const rows = groups.rows;
                for (0..words) |w| {
                    var bits = present[w];
                    while (bits != 0) {
                        const i = w * 64 + @ctz(bits);
                        bits &= bits - 1;
                        const id = ids[i];
                        rows[id] += 1;
                        totals[id] = switch (spec.kind) {
                            .sum, .avg => totals[id] +% a[i],
                            .min => @min(totals[id], a[i]),
                            else => @max(totals[id], a[i]),
                        };
                    }
                }
                return;
            }
            if (op.check) countLanes(groups.rows, ids, act, count);
            if (spec.full) {
                countMasked(counts, ids, nulls);
            } else if (op.b == no_reg) {
                countLanes(counts, ids, present, count);
            } else {
                // ELSE 0: the aggregate's lanes are inputs but NULL THEN values.
                var inputs: Mask = undefined;
                for (0..words) |w| inputs[w] = act[w] & ~nulls[w];
                countLanes(counts, ids, inputs, count);
            }
            if (spec.kind == .count) return;
            switch (spec.kind) {
                .sum, .avg => {
                    // Admission proved every group's total fits i64.
                    if (all) {
                        for (ids, a[0..count]) |id, x| totals[id] +%= x;
                    } else for (0..words) |w| {
                        var bits = present[w];
                        while (bits != 0) {
                            const i = w * 64 + @ctz(bits);
                            totals[r.ids[i]] +%= a[i];
                            bits &= bits - 1;
                        }
                    }
                },
                .min, .max => {
                    const is_min = spec.kind == .min;
                    if (all) {
                        for (ids, a[0..count]) |id, x| totals[id] = if (is_min) @min(totals[id], x) else @max(totals[id], x);
                    } else for (0..words) |w| {
                        var bits = present[w];
                        while (bits != 0) {
                            const i = w * 64 + @ctz(bits);
                            const id = r.ids[i];
                            totals[id] = if (is_min) @min(totals[id], a[i]) else @max(totals[id], a[i]);
                            bits &= bits - 1;
                        }
                    }
                },
                else => unreachable,
            }
        }

        /// counts[id] += 1 for the lanes of `mask` (all of 0..count dense).
        fn countLanes(counts: []i64, ids: []const u32, mask: Mask, count: usize) void {
            if (popcount(mask) == count) {
                for (ids) |id| counts[id] += 1;
            } else countMasked(counts, ids, mask);
        }

        fn countMasked(counts: []i64, ids: []const u32, mask: Mask) void {
            for (0..words) |w| {
                var bits = mask[w];
                while (bits != 0) {
                    counts[ids[w * 64 + @ctz(bits)]] += 1;
                    bits &= bits - 1;
                }
            }
        }

        fn blendLanes(out: *[block_rows]i64, source: *const [block_rows]i64, mask: Mask, count: usize) void {
            var i: usize = 0;
            while (i < count) : (i += 64) {
                const bits = mask[i / 64];
                if (bits == 0) continue;
                if (comptime builtin.zig_backend == .stage2_llvm) if (i + 64 <= count) {
                    const pick: @Vector(64, bool) = @bitCast(if (comptime builtin.cpu.arch.endian() == .big) @bitReverse(bits) else bits);
                    const from: @Vector(64, i64) = source[i..][0..64].*;
                    const into: @Vector(64, i64) = out[i..][0..64].*;
                    out[i..][0..64].* = @select(i64, pick, from, into);
                    continue;
                };
                var rest = bits;
                while (rest != 0) {
                    const j = i + @ctz(rest);
                    out[j] = source[j];
                    rest &= rest - 1;
                }
            }
        }

        fn blendImmediate(out: *[block_rows]i64, k: i64, mask: Mask, count: usize) void {
            var i: usize = 0;
            while (i < count) : (i += 64) {
                const bits = mask[i / 64];
                if (bits == 0) continue;
                if (comptime builtin.zig_backend == .stage2_llvm) if (i + 64 <= count) {
                    const pick: @Vector(64, bool) = @bitCast(if (comptime builtin.cpu.arch.endian() == .big) @bitReverse(bits) else bits);
                    const from: @Vector(64, i64) = @splat(k);
                    const into: @Vector(64, i64) = out[i..][0..64].*;
                    out[i..][0..64].* = @select(i64, pick, from, into);
                    continue;
                };
                var rest = bits;
                while (rest != 0) {
                    out[i + @ctz(rest)] = k;
                    rest &= rest - 1;
                }
            }
        }

        fn compareLanes(op: ast.Op, a: *const [block_rows]i64, b: *const [block_rows]i64, count: usize, out: *Mask) void {
            var i: usize = 0;
            while (i < count) : (i += 64) {
                const n: usize = @min(@as(usize, 64), count - i);
                var bits: u64 = 0;
                if (comptime builtin.zig_backend == .stage2_llvm) {
                    if (n == 64) {
                        const x: @Vector(64, i64) = a[i..][0..64].*;
                        const y: @Vector(64, i64) = b[i..][0..64].*;
                        const hit: @Vector(64, bool) = switch (op) {
                            .eq => x == y, .ne => x != y, .lt => x < y, .le => x <= y, .gt => x > y, .ge => x >= y,
                            else => unreachable,
                        };
                        bits = @bitCast(hit);
                        if (comptime builtin.cpu.arch.endian() == .big) bits = @bitReverse(bits);
                        out[i / 64] = bits;
                        continue;
                    }
                }
                for (0..n) |j| {
                    const x = a[i + j];
                    const y = b[i + j];
                    const hit = switch (op) {
                        .eq => x == y, .ne => x != y, .lt => x < y, .le => x <= y, .gt => x > y, .ge => x >= y,
                        else => unreachable,
                    };
                    bits |= @as(u64, @intFromBool(hit)) << @intCast(j);
                }
                out[i / 64] = bits;
            }
        }

        /// Whether whole 64-lane words take vector compares (the LLVM backend).
        const vector_words = builtin.zig_backend == .stage2_llvm;

        /// 64 lanes' booleans as a mask word (lane j at bit j).
        inline fn maskWord(hit: @Vector(64, bool)) u64 {
            const bits: u64 = @bitCast(hit);
            return if (comptime builtin.cpu.arch.endian() == .big) @bitReverse(bits) else bits;
        }

        /// The bytes at `table[index[i]]` for 64 lanes (a gather), as a vector.
        inline fn gatherBytes(table: []const u8, index: *const [64]u32) @Vector(64, u8) {
            var bytes: [64]u8 = undefined;
            for (&bytes, index) |*b, i| b.* = table[i];
            return bytes;
        }

        fn compareImmediate(op: ast.Op, a: *const [block_rows]i64, k: i64, count: usize, out: *Mask) void {
            var i: usize = 0;
            while (i < count) : (i += 64) {
                const n: usize = @min(@as(usize, 64), count - i);
                var bits: u64 = 0;
                if (comptime builtin.zig_backend == .stage2_llvm) {
                    if (n == 64) {
                        const x: @Vector(64, i64) = a[i..][0..64].*;
                        const y: @Vector(64, i64) = @splat(k);
                        const hit: @Vector(64, bool) = switch (op) {
                            .eq => x == y, .ne => x != y, .lt => x < y, .le => x <= y, .gt => x > y, .ge => x >= y,
                            else => unreachable,
                        };
                        bits = @bitCast(hit);
                        if (comptime builtin.cpu.arch.endian() == .big) bits = @bitReverse(bits);
                        out[i / 64] = bits;
                        continue;
                    }
                }
                for (0..n) |j| {
                    const x = a[i + j];
                    const hit = switch (op) {
                        .eq => x == k, .ne => x != k, .lt => x < k, .le => x <= k, .gt => x > k, .ge => x >= k,
                        else => unreachable,
                    };
                    bits |= @as(u64, @intFromBool(hit)) << @intCast(j);
                }
                out[i / 64] = bits;
            }
        }
    };
}
