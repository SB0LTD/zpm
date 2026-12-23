//! ORDER BY sort probe: the executor's row comparator (RowSorter: a work
//! checkpoint, NULL placement, Cell compare) over materialized rows, for
//! the previous stable merge sort, pgSort (PostgreSQL's qsort) and
//! pgSortAbbreviated (abbreviated first keys), which must return pgSort's
//! exact order. Shapes: random,
//! few distinct, presorted, reversed, nearly sorted, descending with ties;
//! int and text keys; 1K, 100K and 1M rows. Times are medians.
//!
//!   sort-bench [max-rows]
const std = @import("std");
const builtin = @import("builtin");
const sql = @import("sql");
const page_region = @import("page_region");

const DB = sql.Database(.{ .tables = 1, .columns = 2, .rows_per_table = 16, .text_bytes = 128, .name_bytes = 32 });
const Cell = DB.Cell;
const width = 2;
var io: std.Io = undefined;

const Win = struct {
    extern "kernel32" fn QueryPerformanceCounter(*i64) callconv(.winapi) c_int;
    extern "kernel32" fn QueryPerformanceFrequency(*i64) callconv(.winapi) c_int;
};

fn nowNs() u64 {
    if (builtin.os.tag == .windows) {
        var ticks: i64 = 0;
        var frequency: i64 = 1;
        _ = Win.QueryPerformanceCounter(&ticks);
        _ = Win.QueryPerformanceFrequency(&frequency);
        return @intCast(@divTrunc(@as(i128, ticks) * 1_000_000_000, frequency));
    }
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

fn out(comptime fmt: []const u8, args: anytype) void {
    var buffer: [4096]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, fmt, args) catch return;
    std.Io.File.stdout().writeStreamingAll(io, text) catch {};
}

fn argument(init: std.process.Init, index: usize) []const u8 {
    const vector = init.minimal.args.vector;
    if (builtin.os.tag != .windows) return if (vector.len > index) std.mem.span(vector[index]) else "";
    var word: usize = 0;
    var len: usize = 0;
    var buffer = &argument_bytes;
    var inside = false;
    for (vector) |unit| {
        const blank = unit == ' ' or unit == '\t' or unit == 0;
        if (blank) {
            if (inside and word == index) break;
            if (inside) word += 1;
            inside = false;
            continue;
        }
        inside = true;
        if (word == index and len < buffer.len) {
            buffer[len] = if (unit < 128) @intCast(unit) else 0;
            len += 1;
        }
    }
    return buffer[0..len];
}
var argument_bytes: [64]u8 = undefined;

const Key = struct { column: usize, descending: bool, nulls_first: bool };

/// RowSorter.order (exec.sig) with a counting control in place of the
/// session's.
const RowSorter = struct {
    cells: []const Cell,
    keys: []const Key,
    control: *sql.ExecutionControl,
    comparisons: *u64,

    pub fn order(self: *const RowSorter, a: u32, b: u32) sql.Error!i8 {
        try self.checkpoint();
        return self.compareFrom(a, b, 0);
    }

    pub fn checkpoint(self: *const RowSorter) sql.Error!void {
        try self.control.checkpoint();
        self.comparisons.* += 1;
    }

    pub fn compareFrom(self: *const RowSorter, a: u32, b: u32, first: usize) sql.Error!i8 {
        for (self.keys[first..]) |key| {
            const x = &self.cells[a + key.column];
            const y = &self.cells[b + key.column];
            const x_null = x.* == .null_value;
            const y_null = y.* == .null_value;
            if (x_null or y_null) {
                if (x_null and y_null) continue;
                return if (x_null == key.nulls_first) -1 else 1;
            }
            const result = DB.compareCells(x, y);
            if (result != 0) return if (key.descending) -result else result;
        }
        return 0;
    }
};

const Shape = enum { random, few_distinct, presorted, reversed, nearly_sorted, desc_ties };
const KeyKind = enum { int, text };

var rng: u64 = 0x9e3779b97f4a7c15;
fn next() u64 {
    rng ^= rng << 13;
    rng ^= rng >> 7;
    rng ^= rng << 17;
    return rng;
}

/// Key values in scan order; the sort direction is ascending except for
/// reversed and desc_ties, which sort DESC over ascending storage.
fn keyValue(shape: Shape, i: usize, n: usize) i64 {
    return switch (shape) {
        .random => @intCast(next() % (n * 16)),
        .few_distinct => @intCast(next() % 10),
        .presorted, .reversed => @intCast(i * 3),
        .nearly_sorted => @intCast(i * 3),
        .desc_ties => @intCast(i / 4),
    };
}

fn fill(cells: []Cell, shape: Shape, kind: KeyKind, n: usize) void {
    rng = 0x9e3779b97f4a7c15 ^ (@as(u64, @intFromEnum(shape)) << 32) ^ n;
    var text: [32]u8 = undefined;
    for (0..n) |i| {
        const v = keyValue(shape, i, n);
        cells[i * width] = switch (kind) {
            .int => .{ .integer = v },
            .text => .{ .text = DB.Text.fromValueBytes(std.fmt.bufPrint(&text, "key-{d:0>12}", .{@as(u64, @intCast(v))}) catch unreachable) },
        };
        cells[i * width + 1] = .{ .integer = @intCast(i) };
    }
    if (shape == .nearly_sorted) {
        // 1% of rows swapped with a random other row.
        for (0..n / 100) |_| {
            const a = next() % n;
            const b = next() % n;
            const held = cells[a * width];
            cells[a * width] = cells[b * width];
            cells[b * width] = held;
        }
    }
}

const Algo = enum { merge, pg, abbrev };

/// exec.sig abbreviateRows, for the integer and text keys made here.
fn abbreviateRows(cells: []const Cell, handles: []const u32, key: Key, keys_out: []u64) ?bool {
    const null_key: u64 = if (key.nulls_first) 0 else 0xffffffffffffffff;
    var tag: ?DB.CellTag = null;
    var shared: usize = 0;
    var sample: []const u8 = &.{};
    for (handles) |handle| {
        const cell = &cells[handle + key.column];
        if (cell.* == .null_value) continue;
        const cell_tag: DB.CellTag = cell.*;
        if (tag) |known| {
            if (known != cell_tag) return null;
        } else {
            tag = cell_tag;
            if (cell_tag == .text) {
                sample = cell.text.slice();
                shared = sample.len;
            }
        }
        if (cell_tag == .text) {
            const bytes = cell.text.slice();
            shared = @min(shared, bytes.len);
            shared = std.mem.indexOfDiff(u8, sample[0..shared], bytes[0..shared]) orelse shared;
        }
    }
    var exact = tag != null and tag.? != .text;
    for (handles, keys_out) |handle, *slot| {
        const cell = &cells[handle + key.column];
        if (cell.* == .null_value) {
            slot.* = null_key;
            continue;
        }
        const ascending: u64 = switch (cell.*) {
            .integer => |value| sql.sortSignedKey(value),
            .text => |*value| sql.sortBytesKey(value.slice(), shared),
            else => unreachable,
        };
        slot.* = if (key.descending) ~ascending else ascending;
        if (slot.* == null_key) exact = false;
    }
    return exact;
}

fn runOnce(algo: Algo, items: []u32, scratch: []u32, sorter: *const RowSorter) !u64 {
    const start = nowNs();
    switch (algo) {
        .merge => _ = try sql.mergeSort(items, scratch[0..items.len], sorter),
        .pg => try sql.pgSort(items, sorter),
        .abbrev => {
            const n = items.len;
            const keys: []u64 = @as([*]u64, @ptrCast(@alignCast(scratch.ptr)))[0..n];
            const exact = abbreviateRows(sorter.cells, items, sorter.keys[0], keys) orelse return error.Unsupported;
            try sql.pgSortAbbreviated(items, keys, scratch[2 * n ..][0..n], sorter, exact);
        },
    }
    return nowNs() - start;
}

pub fn main(init: std.process.Init) !void {
    io = init.io;
    const max_rows: usize = std.fmt.parseInt(usize, argument(init, 1), 10) catch 1_000_000;
    const cap = 1_000_000;
    const cell_region = try page_region.reserve(cap * width * @sizeOf(Cell));
    const cells: []Cell = @as([*]Cell, @ptrCast(@alignCast(cell_region.bytes.ptr)))[0 .. cap * width];
    const u32_region = try page_region.reserve(cap * 5 * @sizeOf(u32));
    const words: []u32 = @as([*]u32, @ptrCast(@alignCast(u32_region.bytes.ptr)))[0 .. cap * 5];
    const items = words[0..cap];
    const reference = words[cap..][0..cap];
    const scratch = words[2 * cap ..][0 .. 3 * cap];
    var control: sql.ExecutionControl = .{};
    out("shape          key   rows     merge_ms   pg_ms abbrev_ms  pg/mrg abb/mrg   merge_cmp   pg_cmp\n", .{});
    for ([_]usize{ 32, 1000, 100_000, 1_000_000 }) |n| {
        if (n > max_rows) continue;
        for ([_]KeyKind{ .int, .text }) |kind| {
            for (std.enums.values(Shape)) |shape| {
                fill(cells, shape, kind, n);
                const descending = shape == .reversed or shape == .desc_ties;
                const keys = [_]Key{.{ .column = 0, .descending = descending, .nulls_first = descending }};
                var times: [3][7]u64 = undefined;
                var counts: [3]u64 = .{ 0, 0, 0 };
                const reps: usize = if (n <= 1000) 7 else if (n <= 100_000) 5 else 3;
                for (0..reps) |rep| {
                    for (std.enums.values(Algo), 0..) |algo, ai| {
                        for (items[0..n], 0..) |*item, i| item.* = @intCast(i * width);
                        var comparisons: u64 = 0;
                        control.reset(0);
                        const sorter: RowSorter = .{ .cells = cells, .keys = &keys, .control = &control, .comparisons = &comparisons };
                        var total: u64 = 0;
                        // Small inputs repeat inside one timing.
                        const inner: usize = if (n <= 64) 2000 else if (n <= 1000) 50 else 1;
                        for (0..inner) |_| {
                            for (items[0..n], 0..) |*item, i| item.* = @intCast(i * width);
                            comparisons = 0;
                            total += try runOnce(algo, items[0..n], scratch, &sorter);
                        }
                        times[ai][rep] = total / inner;
                        counts[ai] = comparisons;
                        if (algo == .pg) @memcpy(reference[0..n], items[0..n]);
                        if (algo == .abbrev and !std.mem.eql(u32, reference[0..n], items[0..n])) {
                            out("MISMATCH {s} {s} {d}\n", .{ @tagName(shape), @tagName(kind), n });
                            return error.Mismatch;
                        }
                    }
                }
                var med: [3]f64 = undefined;
                for (0..3) |ai| {
                    std.mem.sort(u64, times[ai][0..reps], {}, std.sort.asc(u64));
                    med[ai] = @as(f64, @floatFromInt(times[ai][reps / 2])) / 1e6;
                }
                out("{s:<14} {s:<5} {d:>8} {d:>9.3} {d:>8.3} {d:>9.3}  {d:>6.2}  {d:>6.2}  {d:>10} {d:>8}\n", .{ @tagName(shape), @tagName(kind), n, med[0], med[1], med[2], med[1] / med[0], med[2] / med[0], counts[0], counts[1] });
            }
        }
    }
}
