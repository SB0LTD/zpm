//! ts_rank (B11 wave 7, functions lane; production-readiness finding
//! U-30), after PostgreSQL 18's tsrank.c calc_rank: calc_rank_and for a
//! query whose top operator is & or <->, calc_rank_or otherwise, then the
//! normalization bits. Arithmetic follows tsrank.c's float / double mix so
//! the float4 results match native output.
const std = @import("std");
const types = @import("types.sig");
const Error = types.Error;

/// ts_rank's default weights {D, C, B, A}.
pub const default_weights = [4]f32{ 0.1, 0.2, 0.4, 1.0 };

const max_entry_pos: u16 = 1 << 14;

fn wordDistance(w: i32) f32 {
    if (w > 100) return 1e-30;
    const scaled: f64 = @as(f64, @as(f32, @floatFromInt(w))) / 1.5 - 2;
    return @floatCast(1.0 / (1.005 + 0.05 * @exp(scaled)));
}

pub fn Rank(comptime TS: type) type {
    return struct {
        const Vector = TS.Vector;
        const Query = TS.Query;

        fn lexeme(vector: *const Vector, index: usize) []const u8 {
            const entry = vector.entries[index];
            return vector.bytes[entry.start..][0..entry.len];
        }

        fn positions(vector: *const Vector, index: usize) []const u16 {
            const entry = vector.entries[index];
            return vector.positions[entry.pos_start..][0..entry.pos_count];
        }

        fn operandText(query: *const Query, node: usize) []const u8 {
            const n = query.nodes[node];
            return query.bytes[n.start..][0..n.len];
        }

        /// tsCompareString (prefix: whether `b` starts with `a`).
        fn compare(a: []const u8, b: []const u8, prefix: bool) i8 {
            if (prefix) {
                if (b.len < a.len) {
                    for (a[0..b.len], b) |x, y| if (x != y) return if (x < y) -1 else 1;
                    return 1;
                }
                for (a, b[0..a.len]) |x, y| if (x != y) return if (x < y) -1 else 1;
                return 0;
            }
            const common = @min(a.len, b.len);
            for (a[0..common], b[0..common]) |x, y| if (x != y) return if (x < y) -1 else 1;
            if (a.len == b.len) return 0;
            return if (a.len < b.len) -1 else 1;
        }

        /// find_wordentry: the first matching entry and how many match
        /// (a prefix operand matches every lexeme it starts).
        fn find(vector: *const Vector, word: []const u8, prefix: bool, count: *usize) ?usize {
            var low: usize = 0;
            var high: usize = vector.count;
            while (low < high) {
                const mid = (low + high) / 2;
                const order = compare(word, lexeme(vector, mid), prefix);
                if (order > 0) low = mid + 1 else high = mid;
            }
            if (low >= vector.count or compare(word, lexeme(vector, low), prefix) != 0) return null;
            var end = low + 1;
            if (prefix) {
                while (end < vector.count and compare(word, lexeme(vector, end), true) == 0) end += 1;
            }
            count.* = end - low;
            return low;
        }

        /// SortAndUniqItems: the distinct operand words, sorted
        /// (tsCompareString); 54000 beyond `out`.
        fn operands(query: *const Query, out: []u16) Error!usize {
            var count: usize = 0;
            for (query.nodes[0..query.count], 0..) |n, index| {
                if (n.kind != .operand) continue;
                const word = operandText(query, index);
                var duplicate = false;
                for (out[0..count]) |seen| {
                    if (std.mem.eql(u8, operandText(query, seen), word)) duplicate = true;
                }
                if (duplicate) continue;
                if (count == out.len) return error.ProgramLimitExceeded;
                // Insert in order (compareQueryOperand: tsCompareString).
                var at = count;
                while (at > 0 and compare(operandText(query, out[at - 1]), word, false) > 0) : (at -= 1) out[at] = out[at - 1];
                out[at] = @intCast(index);
                count += 1;
            }
            return count;
        }

        fn weight(w: *const [4]f32, position: u16) f32 {
            return w[position >> 14];
        }

        fn rankOr(w: *const [4]f32, vector: *const Vector, query: *const Query, items: []const u16) f32 {
            var res: f32 = 0;
            const null_position = [1]u16{0};
            for (items) |item| {
                var count: usize = 0;
                const first = find(vector, operandText(query, item), query.nodes[item].prefix, &count) orelse continue;
                for (first..first + count) |entry| {
                    const held = positions(vector, entry);
                    const list: []const u16 = if (held.len == 0) &null_position else held;
                    var resj: f32 = 0;
                    var wjm: f32 = -1;
                    var jm: usize = 0;
                    for (list, 0..) |position, j| {
                        const square: f32 = @floatFromInt((j + 1) * (j + 1));
                        resj = resj + weight(w, position) / square;
                        if (weight(w, position) > wjm) {
                            wjm = weight(w, position);
                            jm = j;
                        }
                    }
                    const jm_square: f32 = @floatFromInt((jm + 1) * (jm + 1));
                    const term: f64 = @as(f64, wjm + resj - wjm / jm_square) / 1.64493406685;
                    res = @floatCast(@as(f64, res) + term);
                }
            }
            if (items.len > 0) res = res / @as(f32, @floatFromInt(items.len));
            return res;
        }

        fn rankAnd(w: *const [4]f32, vector: *const Vector, query: *const Query, items: []const u16) f32 {
            if (items.len < 2) return rankOr(w, vector, query, items);
            var res: f32 = -1.0;
            // The positions found so far per operand (null: not found).
            var found: [64]?[]const u16 = @splat(null);
            const null_position = [1]u16{max_entry_pos - 1};
            for (items, 0..) |item, i| {
                if (i >= found.len) break;
                var count: usize = 0;
                const first = find(vector, operandText(query, item), query.nodes[item].prefix, &count) orelse continue;
                for (first..first + count) |entry| {
                    const held = positions(vector, entry);
                    const is_null = held.len == 0;
                    found[i] = if (is_null) &null_position else held;
                    const post = found[i].?;
                    for (found[0..i]) |other_slot| {
                        const other = other_slot orelse continue;
                        const other_null = other.ptr == &null_position;
                        for (post) |l| for (other) |p| {
                            var dist: i32 = @as(i32, l & 0x3fff) - @as(i32, p & 0x3fff);
                            if (dist < 0) dist = -dist;
                            if (dist != 0 or is_null or other_null) {
                                if (dist == 0) dist = max_entry_pos;
                                const product: f32 = weight(w, l) * weight(w, p) * wordDistance(dist);
                                const curw: f32 = @floatCast(@sqrt(@as(f64, product)));
                                // tsrank.c: 1.0 is a double literal.
                                res = if (res < 0) curw else @floatCast(1.0 - (1.0 - @as(f64, res)) * (1.0 - @as(f64, curw)));
                            }
                        };
                    }
                }
            }
            return res;
        }

        /// cnt_length: positions, a lexeme without any counting once.
        fn length(vector: *const Vector) usize {
            var total: usize = 0;
            for (0..vector.count) |index| {
                const held = positions(vector, index).len;
                total += if (held == 0) 1 else held;
            }
            return total;
        }

        // ---- ts_rank_cd (calc_rank_cd, Cover, get_docrep) --------------

        /// Document positions one ts_rank_cd keeps (54000 beyond).
        pub const doc_capacity: usize = 512;

        const Mapped = struct { pos: u16, entry: u16, item: u16 };
        const Doc = struct { pos: u16, entry: u16, first: u16, count: u16 };

        /// compareDocR: position, weight, then entry.
        fn mappedLess(a: Mapped, b: Mapped) bool {
            const ap = a.pos & 0x3fff;
            const bp = b.pos & 0x3fff;
            if (ap != bp) return ap < bp;
            if (a.pos >> 14 != b.pos >> 14) return a.pos >> 14 < b.pos >> 14;
            return a.entry < b.entry;
        }

        fn siftMapped(items: []Mapped, start: usize, end: usize) void {
            var root = start;
            while (2 * root + 1 < end) {
                var child = 2 * root + 1;
                if (child + 1 < end and mappedLess(items[child], items[child + 1])) child += 1;
                if (!mappedLess(items[root], items[child])) return;
                std.mem.swap(Mapped, &items[root], &items[child]);
                root = child;
            }
        }

        fn sortMapped(items: []Mapped) void {
            if (items.len < 2) return;
            var start = items.len / 2;
            while (start > 0) {
                start -= 1;
                siftMapped(items, start, items.len);
            }
            var end = items.len;
            while (end > 1) {
                end -= 1;
                std.mem.swap(Mapped, &items[0], &items[end]);
                siftMapped(items, 0, end);
            }
        }

        const Cd = struct {
            query: *const Query,
            docs: [doc_capacity]Doc = undefined,
            doc_len: usize = 0,
            items: [doc_capacity]u16 = undefined,
            control: ?*types.ExecutionControl,
            scratch: Vector = undefined,

            /// TS_execute over the operand positions of docs[start..end]
            /// (inclusive). `reverse` scans right to left, so of equal
            /// positions the rightmost is kept (fillQueryRepresentationData).
            fn holds(self: *Cd, start: usize, end: usize, reverse: bool) Error!bool {
                const query = self.query;
                var words: [64]u16 = undefined;
                var word_count: usize = 0;
                for (query.nodes[0..query.count], 0..) |n, index| {
                    if (n.kind != .operand) continue;
                    const word = operandText(query, index);
                    var known = false;
                    for (words[0..word_count]) |seen| known = known or std.mem.eql(u8, operandText(query, seen), word);
                    if (known) continue;
                    if (word_count == words.len) return error.ProgramLimitExceeded;
                    var at = word_count;
                    while (at > 0 and compare(operandText(query, words[at - 1]), word, false) > 0) : (at -= 1) words[at] = words[at - 1];
                    words[at] = @intCast(index);
                    word_count += 1;
                }
                const v = &self.scratch;
                v.bytes_len = 0;
                v.count = 0;
                v.pos_len = 0;
                for (words[0..word_count]) |word_node| {
                    const word = operandText(query, word_node);
                    const pos_start = v.pos_len;
                    var last: ?u16 = null;
                    var step: usize = 0;
                    while (step <= end - start) : (step += 1) {
                        const d = if (reverse) end - step else start + step;
                        const doc = self.docs[d];
                        var mentions = false;
                        for (self.items[doc.first..][0..doc.count]) |item| mentions = mentions or std.mem.eql(u8, operandText(query, item), word);
                        if (!mentions) continue;
                        const value = doc.pos & 0x3fff;
                        if (last) |previous| if (previous == value) continue;
                        last = value;
                        if (v.pos_len == v.positions.len) return error.ProgramLimitExceeded;
                        v.positions[v.pos_len] = doc.pos;
                        v.pos_len += 1;
                    }
                    if (v.pos_len == pos_start) continue;
                    if (reverse) std.mem.reverse(u16, v.positions[pos_start..v.pos_len]);
                    if (word.len > v.bytes.len - v.bytes_len or v.count == v.entries.len) return error.ProgramLimitExceeded;
                    @memcpy(v.bytes[v.bytes_len..][0..word.len], word);
                    v.entries[v.count] = .{ .start = @intCast(v.bytes_len), .len = @intCast(word.len), .pos_start = @intCast(pos_start), .pos_count = @intCast(v.pos_len - pos_start) };
                    v.bytes_len += word.len;
                    v.count += 1;
                }
                if (self.control) |active| try active.checkpoint();
                return TS.executeOn(v, query, self.control);
            }
        };

        const Extent = struct { pos: usize = 0, p: u32 = 0, q: u32 = 0, begin: usize = 0, end: usize = 0 };

        /// Cover: the next extent satisfying the query.
        fn cover(cd: *Cd, ext: *Extent) Error!bool {
            const len = cd.doc_len;
            while (ext.pos < len) {
                var lastpos = ext.pos;
                var found = false;
                ext.p = std.math.maxInt(u32);
                ext.q = 0;
                var ptr = ext.pos;
                while (ptr < len) : (ptr += 1) {
                    if (try cd.holds(ext.pos, ptr, false)) {
                        const value = cd.docs[ptr].pos & 0x3fff;
                        if (value > ext.q) {
                            ext.q = value;
                            ext.end = ptr;
                            lastpos = ptr;
                            found = true;
                        }
                        break;
                    }
                }
                if (!found) return false;
                var low: isize = @intCast(lastpos);
                while (low >= @as(isize, @intCast(ext.pos))) : (low -= 1) {
                    const at: usize = @intCast(low);
                    if (try cd.holds(at, lastpos, true)) {
                        const value = cd.docs[at].pos & 0x3fff;
                        if (value < ext.p) {
                            ext.begin = at;
                            ext.p = value;
                        }
                        break;
                    }
                }
                if (ext.p <= ext.q) {
                    ext.pos = @intCast(low + 1);
                    return true;
                }
                ext.pos += 1;
            }
            return false;
        }

        /// calc_rank_cd (`weights_in` already defaulted and checked).
        pub noinline fn rankCd(weights_in: *const [4]f32, vector: *const Vector, query: *const Query, method: i64, control: ?*types.ExecutionControl) Error!f32 {
            var invws: [4]f64 = undefined;
            for (&invws, weights_in) |*inverse, w| inverse.* = 1.0 / @as(f64, w);
            var cd: Cd = .{ .query = query, .control = control };
            // get_docrep: every position of every operand's lexemes (in
            // query order), sorted, then joined per (position, entry).
            var mapped: [doc_capacity]Mapped = undefined;
            var cur: usize = 0;
            for (query.nodes[0..query.count], 0..) |n, index| {
                if (n.kind != .operand) continue;
                var count: usize = 0;
                const first = find(vector, operandText(query, index), n.prefix, &count) orelse continue;
                for (first..first + count) |entry| {
                    for (positions(vector, entry)) |position| {
                        if (n.weight != 0 and n.weight & (@as(u8, 1) << @intCast(position >> 14)) == 0) continue;
                        if (cur == mapped.len) return error.ProgramLimitExceeded;
                        mapped[cur] = .{ .pos = position, .entry = @intCast(entry), .item = @intCast(index) };
                        cur += 1;
                    }
                }
            }
            if (cur == 0) return 0;
            sortMapped(mapped[0..cur]);
            for (mapped[0..cur], 0..) |item, index| {
                cd.items[index] = item.item;
                if (index > 0 and item.pos == mapped[index - 1].pos and item.entry == mapped[index - 1].entry) {
                    cd.docs[cd.doc_len - 1].count += 1;
                    continue;
                }
                cd.docs[cd.doc_len] = .{ .pos = item.pos, .entry = item.entry, .first = @intCast(index), .count = 1 };
                cd.doc_len += 1;
            }
            var ext: Extent = .{};
            var wdoc: f64 = 0;
            var sum_dist: f64 = 0;
            var prev_ext_pos: f64 = 0;
            var extents: usize = 0;
            while (try cover(&cd, &ext)) {
                var inv_sum: f64 = 0;
                for (cd.docs[ext.begin .. ext.end + 1]) |doc| inv_sum += invws[doc.pos >> 14];
                const cpos: f64 = @as(f64, @floatFromInt(ext.end - ext.begin + 1)) / inv_sum;
                var noise: i64 = @as(i64, ext.q) - @as(i64, ext.p) - @as(i64, @intCast(ext.end - ext.begin));
                if (noise < 0) noise = @divTrunc(@as(i64, @intCast(ext.end - ext.begin)), 2);
                wdoc += cpos / @as(f64, @floatFromInt(1 + noise));
                const cur_ext_pos: f64 = @as(f64, @floatFromInt(@as(u64, ext.q) + ext.p)) / 2.0;
                if (extents > 0 and cur_ext_pos > prev_ext_pos) sum_dist += 1.0 / (cur_ext_pos - prev_ext_pos);
                prev_ext_pos = cur_ext_pos;
                extents += 1;
            }
            if (method & 0x01 != 0 and vector.count > 0) wdoc /= @log(@as(f64, @floatFromInt(length(vector) + 1)));
            if (method & 0x02 != 0) {
                const len = length(vector);
                if (len > 0) wdoc /= @floatFromInt(len);
            }
            if (method & 0x04 != 0 and extents > 0 and sum_dist > 0) wdoc /= @as(f64, @floatFromInt(extents)) / sum_dist;
            if (method & 0x08 != 0 and vector.count > 0) wdoc /= @floatFromInt(vector.count);
            if (method & 0x10 != 0 and vector.count > 0) wdoc /= @log(@as(f64, @floatFromInt(vector.count + 1))) / @log(2.0);
            if (method & 0x20 != 0) wdoc /= (wdoc + 1);
            return @floatCast(wdoc);
        }

        /// calc_rank.
        pub fn rank(w: *const [4]f32, vector: *const Vector, query: *const Query, method: i64) Error!f32 {
            if (vector.count == 0) return 0;
            const root = query.root orelse return 0;
            var items: [64]u16 = undefined;
            const count = try operands(query, &items);
            if (count == 0) return 0;
            const top = query.nodes[root].kind;
            var res: f32 = if (top == .@"and" or top == .phrase) rankAnd(w, vector, query, items[0..count]) else rankOr(w, vector, query, items[0..count]);
            if (res < 0) res = 1e-20;
            if (method & 0x01 != 0) res = @floatCast(@as(f64, res) / (@log(@as(f64, @floatFromInt(length(vector) + 1))) / @log(2.0)));
            if (method & 0x02 != 0) {
                const len = length(vector);
                if (len > 0) res /= @as(f32, @floatFromInt(len));
            }
            if (method & 0x08 != 0) res /= @as(f32, @floatFromInt(vector.count));
            if (method & 0x10 != 0) res = @floatCast(@as(f64, res) / (@log(@as(f64, @floatFromInt(vector.count + 1))) / @log(2.0)));
            if (method & 0x20 != 0) res /= (res + 1);
            return res;
        }
    };
}
