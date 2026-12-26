//! Hashed equality probes for the general executor (Layer 0, PERF-01/02):
//! hash joins, hashed IN (subquery) membership and the per-statement hash
//! memo of a correlated single-table subquery. Nothing is allocated: the
//! tables live in the caller's query workspace references (u32 handles).
//!
//! The hash is only a filter. A candidate is a build row whose key hash
//! equals the probe's; the executor still evaluates the complete ON, WHERE
//! or comparison on every candidate, so results equal the nested loop's.
//! Two facts make that exact: SQL `=` over these operands is
//! `V.compare(a, b) == 0` (expr.sig compareOp; every collation is
//! deterministic, so text equality is byte equality), and `V.hash` agrees
//! with `V.compare` (equal values hash equally, types.sig). A NULL key never
//! satisfies `=`, so NULL keys are left out of the table.
//!
//! Skipping the non-candidate pairs must not hide an error the nested loop
//! would raise, so the other conjuncts of the condition must be unable to
//! fail (`infallible`): plain columns and literals under comparisons,
//! AND/OR/NOT, IS tests and IN lists.
//!
//! Candidates of one probe are visited in ascending build position (chains
//! are built from the last row back), so output order equals the nested
//! loop's: outer rows in order, matching inner rows in scan order.
const types = @import("types.sig");
const ast = @import("ast.sig");
const none = ast.none;

pub const absent: u32 = 0xffffffff;
/// Equality pairs combined into one key (more conjuncts are re-checked).
pub const key_capacity = 4;
/// Builds smaller than this (or a single probe row) keep the nested loop.
pub const min_pairs: u64 = 64;

pub const Keys = struct {
    count: usize = 0,
    /// Expressions over the probe side (earlier FROM items or an enclosing
    /// query) and over the build side, pairwise equal.
    probe: [key_capacity]u16 = undefined,
    build: [key_capacity]u16 = undefined,
};

/// A chained hash table in workspace references: `codes[n]` (the low 32
/// bits of each build row's key hash), `links[n]` (next position in the
/// bucket, ascending) and `buckets[mask + 1]` (first position or absent).
pub const Table = struct {
    codes: u32 = 0,
    links: u32 = 0,
    buckets: u32 = 0,
    mask: u32 = 0,
    count: u32 = 0,

    pub fn bucketCount(rows: usize) usize {
        var cap: usize = 16;
        while (cap < rows) cap *= 2;
        return cap;
    }

    /// References a table over `rows` build rows needs.
    pub fn refsNeeded(rows: usize) usize {
        return 2 * rows + bucketCount(rows);
    }

    /// Lays a table out at `at` (refsNeeded(rows) references) and empties it.
    pub fn init(refs: []u32, at: usize, rows: usize) Table {
        const cap = bucketCount(rows);
        const table: Table = .{ .codes = @intCast(at), .links = @intCast(at + rows), .buckets = @intCast(at + 2 * rows), .mask = @intCast(cap - 1), .count = @intCast(rows) };
        @memset(refs[table.buckets..][0..cap], absent);
        return table;
    }

    /// Inserts build position `position` at the head of its bucket. Insert
    /// positions in descending order so each chain ascends.
    pub fn insert(self: *const Table, refs: []u32, position: u32, code: u64) void {
        const bucket = self.buckets + (@as(u32, @truncate(code)) & self.mask);
        refs[self.codes + position] = @truncate(code >> 32);
        refs[self.links + position] = refs[bucket];
        refs[bucket] = position;
    }

    /// A build row with a NULL key: never a candidate.
    pub fn skip(self: *const Table, refs: []u32, position: u32) void {
        refs[self.links + position] = absent;
    }

    /// The first candidate at or after chain entry `position` (start with
    /// `head`), or absent.
    pub fn head(self: *const Table, refs: []const u32, code: u64) u32 {
        return self.candidate(refs, refs[self.buckets + (@as(u32, @truncate(code)) & self.mask)], code);
    }

    pub fn next(self: *const Table, refs: []const u32, position: u32, code: u64) u32 {
        return self.candidate(refs, refs[self.links + position], code);
    }

    fn candidate(self: *const Table, refs: []const u32, start: u32, code: u64) u32 {
        var position = start;
        const high: u32 = @truncate(code >> 32);
        while (position != absent) : (position = refs[self.links + position]) {
            if (refs[self.codes + position] == high) return position;
        }
        return absent;
    }
};

/// Combines one key column's hash into a multi-column key hash.
pub fn mix(code: u64, hash: usize) u64 {
    var out = (code ^ @as(u64, hash)) *% 0x9e3779b97f4a7c15;
    out ^= out >> 29;
    return out;
}

pub const seed: u64 = 0x2545f4914f6cdd1d;

pub fn Probes(comptime config: types.Config) type {
    const V = types.Values(config);
    const Ast = ast.Ast(config);
    return struct {
        /// Cell types whose `=` compares with V.compare and cannot raise an
        /// error, and whose V.hash is a plain function of the compared value.
        pub fn hashableType(ty: ast.Type) bool {
            return hashableTag(V.cellTag(types.dataTypeOf(ty)));
        }

        pub fn hashableTag(tag: V.CellTag) bool {
            return switch (tag) {
                .integer, .boolean, .text, .float4, .float8, .numeric, .date, .timestamp, .timestamptz, .bpchar, .uuid, .bytea, .time, .money, .pg_lsn, .xid8, .tid, .regtype, .regproc, .pg_internal_char, .enum_value => true,
                else => false,
            };
        }

        fn node(pool: *const Ast.Pool, id: u16) *const ast.Node {
            return &pool.nodes[id];
        }

        /// A comparison operand whose comparison cannot fail on its type.
        fn comparableOperand(pool: *const Ast.Pool, id: u16) bool {
            const tag = V.cellTag(types.dataTypeOf(node(pool, id).ty));
            return tag != .record and tag != .array;
        }

        /// Evaluating `id` cannot raise an error: columns of any level,
        /// non-failing literals, comparisons of those, AND/OR/NOT, IS tests
        /// and IN lists. Mirrors the executor's prefix-safety rule.
        pub fn infallible(pool: *const Ast.Pool, id: u16, depth: usize) bool {
            if (id == none) return true;
            if (depth > 32) return false;
            const n = node(pool, id);
            return switch (n.kind) {
                .column, .catalog_tableoid, .null_literal, .bool_literal, .int_literal => true,
                .text_literal => n.ty == .unknown or n.ty == .text or n.ty == .name or (n.ty == .date and n.date_bound),
                .binary => switch (n.op) {
                    .eq, .ne, .lt, .le, .gt, .ge, .is_distinct, .is_not_distinct => n.input_ctype != .indeterminate and
                        comparableOperand(pool, n.a) and comparableOperand(pool, n.b) and
                        infallible(pool, n.a, depth + 1) and infallible(pool, n.b, depth + 1),
                    else => false,
                },
                .and_op, .or_op => infallible(pool, n.a, depth + 1) and infallible(pool, n.b, depth + 1),
                .not_op => infallible(pool, n.a, depth + 1),
                .test_op => node(pool, n.a).kind != .row_constructor and node(pool, n.a).kind != .row_compare and infallible(pool, n.a, depth + 1),
                .in_list => blk: {
                    if (n.input_ctype == .indeterminate or !comparableOperand(pool, n.a) or !infallible(pool, n.a, depth + 1)) break :blk false;
                    var item = n.b;
                    var items: usize = 0;
                    while (item != none) : (item = node(pool, item).next) {
                        items += 1;
                        if (items > 1024 or !infallible(pool, item, depth + 1)) break :blk false;
                    }
                    break :blk true;
                },
                else => false,
            };
        }

        /// `probe = build` with plain column operands of one hashable cell
        /// type: build is a column of FROM item `stage` (level 0), probe a
        /// column of an earlier item or of an enclosing query.
        pub fn keyPair(pool: *const Ast.Pool, id: u16, stage: usize) ?[2]u16 {
            return keyPairOf(pool, id, stage, false);
        }

        /// keyPair, whose probe side may (`across`) also be a column of the
        /// item right after `stage`: a LATERAL item that runs before it
        /// (binder acrossKeys).
        pub fn keyPairOf(pool: *const Ast.Pool, id: u16, stage: usize, across: bool) ?[2]u16 {
            const n = node(pool, id);
            if (n.kind != .binary or n.op != .eq or n.input_ctype == .indeterminate) return null;
            const left = keyColumn(pool, n.a) orelse return null;
            const right = keyColumn(pool, n.b) orelse return null;
            const a = node(pool, left);
            const b = node(pool, right);
            if (!hashableType(a.ty) or V.cellTag(types.dataTypeOf(a.ty)) != V.cellTag(types.dataTypeOf(b.ty))) return null;
            if (buildColumn(b, stage) and probeColumn(a, stage, across)) return .{ left, right };
            if (buildColumn(a, stage) and probeColumn(b, stage, across)) return .{ right, left };
            return null;
        }

        /// A column, through casts that keep its cell unchanged (integer
        /// widening, varchar/text without a length): comparing the casts'
        /// values compares the column's own cells.
        pub fn keyColumn(pool: *const Ast.Pool, id: u16) ?u16 {
            var at = id;
            var depth: usize = 0;
            while (node(pool, at).kind == .cast) : (depth += 1) {
                const n = node(pool, at);
                if (depth == 4 or n.a == none or n.domain_cast or n.nominal != 0 or !keepingCast(node(pool, n.a).ty, n.ty, n.typmod)) return null;
                at = n.a;
            }
            return if (node(pool, at).kind == .column) at else null;
        }

        fn integralWidth(ty: ast.Type) usize {
            return switch (ty) {
                .int2 => 2,
                .int4 => 4,
                .int8 => 8,
                else => 0,
            };
        }

        fn keepingCast(from: ast.Type, to: ast.Type, typmod: i32) bool {
            if (from == to and typmod < 0) return true;
            const from_width = integralWidth(from);
            const to_width = integralWidth(to);
            if (from_width != 0 and to_width != 0) return to_width >= from_width;
            return (from == .varchar or from == .text) and (to == .text or (to == .varchar and typmod < 0));
        }

        fn buildColumn(n: *const ast.Node, stage: usize) bool {
            return n.level == 0 and n.relation == stage;
        }

        fn probeColumn(n: *const ast.Node, stage: usize, across: bool) bool {
            return n.level != 0 or n.relation < stage or (across and n.relation == stage + 1);
        }

        /// Collects the equality keys of an AND tree. False when there is
        /// no key or another conjunct could fail (keys stay partial then).
        pub fn collect(pool: *const Ast.Pool, root: u16, stage: usize, keys: *Keys) bool {
            return collectOf(pool, root, stage, false, keys);
        }

        pub fn collectOf(pool: *const Ast.Pool, root: u16, stage: usize, across: bool, keys: *Keys) bool {
            if (root == none) return keys.count != 0;
            var stack: [config.expr_depth + 2]u16 = undefined;
            var used: usize = 1;
            stack[0] = root;
            while (used != 0) {
                used -= 1;
                const id = stack[used];
                const n = node(pool, id);
                if (n.kind == .and_op) {
                    if (used + 2 > stack.len) return false;
                    stack[used] = n.b;
                    stack[used + 1] = n.a;
                    used += 2;
                    continue;
                }
                if (keys.count < key_capacity) if (keyPairOf(pool, id, stage, across)) |pair| {
                    keys.probe[keys.count] = pair[0];
                    keys.build[keys.count] = pair[1];
                    keys.count += 1;
                    continue;
                };
                if (!infallible(pool, id, 0)) return false;
            }
            return keys.count != 0;
        }

        /// Hash of one key value, or null for NULL (never equal).
        pub fn cellCode(code: u64, cell: *const V.Cell) ?u64 {
            if (cell.* == .null_value) return null;
            return mix(code, V.hash(cell));
        }
    };
}
