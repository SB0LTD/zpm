//! What PostgreSQL promises about rows whose ORDER BY keys tie: the rows
//! come out ordered by the keys, and they are the same rows, but the order
//! among equal keys belongs to the plan (qsort, bounded heap, index scan).
//! A LIMIT / OFFSET page holds the same keys, but which of the rows equal
//! to the page's boundary key fill it is the plan's choice too
//! (tuplesort's bounded heap; contract-sql-top-n, 4d78b422).
//!
//! Results are compared as rendered text: rows separated by ';', columns
//! by '|'. A statement with a top-level ORDER BY is rewritten so that its
//! ORDER BY keys lead the select list (`keyed`, select items equal to a
//! key are not repeated), which makes the keys visible in the rows;
//! `sameKeyed` then checks the promise.

const std = @import("std");

pub const Keyed = struct {
    text: []const u8,
    /// Leading key columns in the rewritten statement's rows.
    keys: usize,
    /// LIMIT / FETCH: the last row's key is a page boundary.
    bounded: bool,
    /// OFFSET: the first row's key is a page boundary.
    offset: bool,
};

fn upperIs(text: []const u8, at: usize, word: []const u8) bool {
    if (at + word.len > text.len) return false;
    return std.ascii.eqlIgnoreCase(text[at..][0..word.len], word);
}

/// Index of the last top-level (outside parentheses and quotes) `word`,
/// or null.
fn topLevel(text: []const u8, word: []const u8, first: bool) ?usize {
    var depth: usize = 0;
    var quoted = false;
    var found: ?usize = null;
    var at: usize = 0;
    while (at < text.len) : (at += 1) {
        const c = text[at];
        if (quoted) {
            if (c == '\'') quoted = false;
            continue;
        }
        switch (c) {
            '\'' => quoted = true,
            '(' => depth += 1,
            ')' => depth -|= 1,
            else => if (depth == 0 and upperIs(text, at, word)) {
                found = at;
                if (first) return at;
            },
        }
    }
    return found;
}

/// Splits `text` at top-level commas into `out`; the count, or null.
fn splitItems(text: []const u8, out: [][]const u8) ?usize {
    var count: usize = 0;
    var depth: usize = 0;
    var quoted = false;
    var start: usize = 0;
    for (text, 0..) |c, at| {
        if (quoted) {
            if (c == '\'') quoted = false;
            continue;
        }
        switch (c) {
            '\'' => quoted = true,
            '(' => depth += 1,
            ')' => depth -|= 1,
            ',' => if (depth == 0) {
                if (count == out.len) return null;
                out[count] = std.mem.trim(u8, text[start..at], " ");
                count += 1;
                start = at + 1;
            },
            else => {},
        }
    }
    if (count == out.len) return null;
    out[count] = std.mem.trim(u8, text[start..], " ");
    return count + 1;
}

fn stripSuffix(item: []const u8, suffix: []const u8) []const u8 {
    if (item.len > suffix.len and std.ascii.eqlIgnoreCase(item[item.len - suffix.len ..], suffix)) return std.mem.trimEnd(u8, item[0 .. item.len - suffix.len], " ");
    return item;
}

const Appender = struct {
    buffer: []u8,
    len: usize = 0,
    fn writeAll(self: *Appender, bytes: []const u8) error{NoSpaceLeft}!void {
        if (self.len + bytes.len > self.buffer.len) return error.NoSpaceLeft;
        @memcpy(self.buffer[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
    }
};

fn asAt(target: []const u8) ?usize {
    var at: usize = 0;
    while (at + 4 <= target.len) : (at += 1) if (upperIs(target, at, " AS ")) return at;
    return null;
}

/// `source` with its ORDER BY keys leading the select list, or null when
/// it has no top-level ORDER BY (or a shape this rewrite does not know).
pub fn keyed(source: []const u8, buffer: []u8) ?Keyed {
    if (!upperIs(source, 0, "SELECT ")) return null;
    const order_at = topLevel(source, " ORDER BY ", false) orelse return null;
    const keys_start = order_at + " ORDER BY ".len;
    const tail = source[keys_start..];
    var keys_end = tail.len;
    for ([_][]const u8{ " LIMIT ", " OFFSET ", " FETCH " }) |word| {
        if (topLevel(tail, word, true)) |at| keys_end = @min(keys_end, at);
    }
    const bounded = topLevel(tail, " LIMIT ", true) != null or topLevel(tail, " FETCH ", true) != null;
    const offset = topLevel(tail, " OFFSET ", true) != null;
    var head: usize = "SELECT ".len;
    var distinct: []const u8 = "";
    if (upperIs(source, head, "DISTINCT ")) {
        if (upperIs(source, head, "DISTINCT ON")) return null;
        distinct = "DISTINCT ";
        head += distinct.len;
    }
    const list_end = topLevel(source[head..order_at], " FROM ", true) orelse (order_at - head);
    var targets: [64][]const u8 = undefined;
    const target_count = splitItems(source[head..][0..list_end], &targets) orelse return null;
    var items: [16][]const u8 = undefined;
    const count = splitItems(tail[0..keys_end], &items) orelse return null;
    var writer: Appender = .{ .buffer = buffer };
    writer.writeAll("SELECT ") catch return null;
    writer.writeAll(distinct) catch return null;
    var key_text: [16][]const u8 = undefined;
    for (items[0..count], 0..) |raw, key_index| {
        var item = stripSuffix(stripSuffix(raw, " NULLS FIRST"), " NULLS LAST");
        item = stripSuffix(stripSuffix(item, " ASC"), " DESC");
        // An output ordinal or an output alias names a select item.
        if (std.fmt.parseInt(usize, item, 10)) |ordinal| {
            if (ordinal == 0 or ordinal > target_count) return null;
            item = targets[ordinal - 1];
        } else |_| for (targets[0..target_count]) |target| {
            const as = asAt(target) orelse continue;
            if (std.mem.eql(u8, std.mem.trim(u8, target[as + 4 ..], " \""), item)) item = target[0..as];
        }
        key_text[key_index] = item;
        if (key_index != 0) writer.writeAll(", ") catch return null;
        writer.writeAll(item) catch return null;
    }
    // The select items, less those the keys already show (a column
    // capacity holds the select list, not twice it).
    for (targets[0..target_count]) |target| {
        for (key_text[0..count]) |key| {
            if (std.mem.eql(u8, key, target)) break;
        } else {
            writer.writeAll(", ") catch return null;
            writer.writeAll(target) catch return null;
        }
    }
    writer.writeAll(source[head + list_end ..]) catch return null;
    return .{ .text = buffer[0..writer.len], .keys = count, .bounded = bounded, .offset = offset };
}

const max_rows = 4096;

fn rows(text: []const u8, out: *[max_rows][]const u8) ?usize {
    if (text.len == 0) return 0;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, text, ';');
    while (it.next()) |row| {
        if (count == max_rows) return null;
        out[count] = row;
        count += 1;
    }
    return count;
}

/// The first `keys` columns of a rendered row.
pub fn keyOf(row: []const u8, keys: usize) []const u8 {
    var seen: usize = 0;
    for (row, 0..) |c, at| if (c == '|') {
        seen += 1;
        if (seen == keys) return row[0..at];
    };
    return row;
}

var left_rows: [max_rows][]const u8 = undefined;
var right_rows: [max_rows][]const u8 = undefined;
var used: [max_rows]bool = undefined;

/// PostgreSQL's promise for two renderings of one keyed statement: the
/// same number of rows, the same key in every position, and the same rows
/// apart from those equal to a page boundary's key.
pub fn sameKeyed(left: []const u8, right: []const u8, keys: usize, bounded: bool, offset: bool) bool {
    const n = rows(left, &left_rows) orelse return false;
    const m = rows(right, &right_rows) orelse return false;
    if (n != m) return false;
    for (left_rows[0..n], right_rows[0..n]) |a, b| if (!std.mem.eql(u8, keyOf(a, keys), keyOf(b, keys))) return false;
    if (n == 0) return true;
    const last = keyOf(left_rows[n - 1], keys);
    const first = keyOf(left_rows[0], keys);
    @memset(used[0..n], false);
    for (left_rows[0..n]) |a| {
        const key = keyOf(a, keys);
        if (bounded and std.mem.eql(u8, key, last)) continue;
        if (offset and std.mem.eql(u8, key, first)) continue;
        for (right_rows[0..n], 0..) |b, index| {
            if (!used[index] and std.mem.eql(u8, a, b)) {
                used[index] = true;
                break;
            }
        } else return false;
    }
    return true;
}
