//! The card's kernels and passes against the processor's, which are proved by
//! differences. The tests run them with threads that the processor plays;
//! tools/train_card_check.sig runs the same on a card.
const std = @import("std");
const cpu = @import("tts_kokoro").kernels;
const quantize = @import("model_export").quantize;
const Pool = @import("task_pool").Pool;
const card = @import("card.sig");
const kernels = @import("card_kernels.sig");
const teams = @import("card_teams.sig");
const play = @import("card_play.sig");
const Engine = @import("card_model.sig").Engine;
const delta = @import("delta.sig");
const answers = @import("answers.sig");
const M = @import("matrix.sig").Matrix(f32);
const Memory = @import("memory.sig").Memory;
const model = @import("model.sig");
const model_test = @import("model_test.sig");
const optimizer = @import("optimizer.sig");
const random = @import("random.sig");
const lineOf = kernels.lineOf;
const args = kernels.args;
const lower = kernels.lower;
const upper = kernels.upper;

pub const Bench = struct {
    d: card.Device,
    memory: *Memory,
    pool: *Pool,
    /// For cards_test.sig: a device for each card. Empty: pieces of `d`.
    cards: []card.Device = &.{},
    print: bool = false,
    failed: bool = false,
    /// Differences larger than this part of the whole are wrong.
    pub fn compare(b: *Bench, name: []const u8, got: []const f32, want: []const f32, limit: f64) !void {
        var off: f64 = 0;
        var length: f64 = 0;
        for (got, want) |g, w| {
            off += (@as(f64, g) - w) * (@as(f64, g) - w);
            length += @as(f64, w) * w;
        }
        const part = @sqrt(off / @max(length, 1e-60));
        const good = part <= limit;
        if (b.print or !good) std.debug.print("  {s}: off by {e:.1} of its length (limit {e:.0}){s}\n", .{ name, part, limit, if (good) "" else " WRONG" });
        if (good) return;
        b.failed = true;
        if (!b.print) return error.OtherResult;
    }
    /// Numbers of bf16 with few zeros, the same on the host and the device.
    fn halves(b: *Bench, key: u64, rows: usize, cols: usize, size: f64) !struct { f: []f32, at: u64 } {
        const line = lineOf(cols);
        const f = try b.memory.take(f32, rows * line);
        const h = try b.memory.take(u16, rows * line);
        for (0..rows) |r| for (0..cols) |c| {
            const i = r * line + c;
            h[i] = kernels.toBrain(@floatCast((random.unit(key, i) * 2 - 1) * size));
            f[i] = kernels.fromBrain(h[i]);
        };
        const at = try b.d.take(h.len * 2);
        try b.d.put(at, std.mem.sliceAsBytes(h));
        return .{ .f = f, .at = at };
    }
    fn reals(b: *Bench, key: u64, n: usize, size: f64) !struct { f: []f32, at: u64 } {
        const f = try b.memory.take(f32, n);
        for (f, 0..) |*x, i| x.* = @floatCast((random.unit(key, i) * 2 - 1) * size);
        const at = try b.d.take(n * 4);
        try b.d.put(at, std.mem.sliceAsBytes(f));
        return .{ .f = f, .at = at };
    }
    fn back(b: *Bench, at: u64, n: usize) ![]f32 {
        const f = try b.memory.take(f32, n);
        try b.d.get(std.mem.sliceAsBytes(f), at);
        return f;
    }

    pub fn operators(b: *Bench) !void {
        const mark = b.d.used;
        defer b.d.used = mark;
        inline for (.{ .{ 397, 266, 80 }, .{ 150, 16, 200 }, .{ 11, 130, 93 }, .{ 129, 65, 7 } }) |size| inline for (.{ .product, .product_back, .product_grad }) |way| {
            b.d.used = mark;
            try b.product(way, size[0], size[1], size[2]);
        };
        try b.means();
        inline for (.{ .{ 8, 4, 2, 70 }, .{ 64, 2, 1, 200 }, .{ 96, 4, 4, 131 }, .{ 128, 3, 1, 150 } }) |c| {
            b.d.used = mark;
            try b.attention(c[0], c[1], c[2], c[3], false, false);
            b.d.used = mark;
            try b.attention(c[0], c[1], c[2], c[3], true, false);
            b.d.used = mark;
            try b.attention(c[0], c[1], c[2], c[3], false, true);
            b.d.used = mark;
            try b.attention(c[0], c[1], c[2], c[3], true, true);
        }
        b.d.used = mark;
        try b.layers();
        b.d.used = mark;
        try b.words();
        b.d.used = mark;
        try b.steps();
        b.d.used = mark;
        try b.stateRule();
        b.d.used = mark;
        try b.tables();
    }

    /// Weights between two numbers of 16 bits stay right on the whole.
    fn means(b: *Bench) !void {
        const n = 1 << 16;
        const from = try b.d.take(n * 4);
        const to = try b.d.take(n * 2);
        const x = try b.memory.take(f32, n);
        const got = try b.memory.take(u16, n);
        @memset(x, 1 + 0.1 / 128.0);
        try b.d.put(from, std.mem.sliceAsBytes(x));
        try b.d.run(.convert, n, args(.{ from, to }, .{ @backingInt(kernels.Type.f32), 256, 256, 256, 1 }, .{}));
        try b.d.get(std.mem.sliceAsBytes(got), to);
        var up: f64 = 0;
        for (got) |h| up += (kernels.fromBrain(h) - 1) * 128;
        try b.compare("weights between two numbers", &.{@floatCast(up / n)}, &.{0.1}, 0.03);
    }
    fn product(b: *Bench, comptime way: card.Team, rows: usize, cols: usize, inner: usize) !void {
        const x = if (way == .product_grad) try b.halves(1, inner, rows, 1) else try b.halves(1, rows, inner, 1);
        const w = if (way == .product) try b.halves(2, cols, inner, 1) else try b.halves(2, inner, cols, 1);
        const x_line = lineOf(if (way == .product_grad) rows else inner);
        const w_line = lineOf(if (way == .product) inner else cols);
        const line = cols + 3;
        const old = try b.reals(3, rows * line, 1);
        // With an adapter's matrices and a bias, where the kernel may have them.
        const r = 5;
        const x2 = try b.halves(4, rows, r, 1);
        const down = way == .product_back;
        const w2 = if (down) try b.halves(5, r, cols, 1) else try b.halves(5, cols, r, 1);
        const w2_line = lineOf(if (down) cols else r);
        const bias = try b.reals(6, cols, 1);
        const more = way != .product_grad;
        const n = .{ inner, cols, rows, x_line, w_line, line, 2, 1, if (more) r else 0, w2_line };
        const p = .{ x.at, w.at, old.at, x2.at, w2.at, if (more) bias.at else 0 };
        try b.d.team(way, teams.productBlocks(cols, rows), 0, args(p, n, .{0.5}));
        const got = try b.back(old.at, old.f.len);
        // The same as bf16.
        var n16 = args(p, n, .{0.5});
        const thin = lineOf(cols);
        n16.n[5] = @intCast(thin);
        n16.n[7] = 2;
        n16.p[2] = try b.d.take(rows * thin * 2);
        try b.d.team(way, teams.productBlocks(cols, rows), 0, n16);
        const h = try b.memory.take(u16, rows * thin);
        try b.d.get(std.mem.sliceAsBytes(h), n16.p[2]);
        const before = try b.memory.take(f32, old.f.len);
        @memcpy(before, old.f);
        const isa = cpu.Isa.detect();
        (M.Product{ .rows = rows, .cols = cols, .depth = inner, .scale = 0.5, .a = x.f.ptr, .a_stride = x_line, .a_turned = way == .product_grad, .b = .of(w.f.ptr, w_line), .b_turned = way == .product, .c = old.f.ptr, .c_stride = line }).run(isa, b.pool);
        if (more) {
            (M.Product{ .rows = rows, .cols = cols, .depth = r, .scale = 0.5, .a = x2.f.ptr, .a_stride = lineOf(r), .b = .of(w2.f.ptr, w2_line), .b_turned = way == .product, .c = old.f.ptr, .c_stride = line }).run(isa, b.pool);
            for (0..rows) |i| for (old.f[i * line ..][0..cols], bias.f) |*o, v| {
                o.* += v;
            };
        }
        const small = try b.memory.take(f32, h.len);
        const want = try b.memory.take(f32, h.len);
        for (small, want, h, 0..) |*o, *v, x16, i| {
            const at = i / thin * line + i % thin;
            o.* = kernels.fromBrain(x16);
            v.* = if (i % thin < cols) old.f[at] - before[at] else 0;
        }
        try b.compare("  as 16 bits", small, want, 4e-3);
        try b.compare(@tagName(way), got, old.f, 1e-5);
    }

    /// `fine`: queries and keys in two parts, with one lane that is large in
    /// all of them, as real models have.
    fn attention(b: *Bench, comptime size: usize, comptime heads: usize, comptime share: usize, comptime n: usize, all_see: bool, fine: bool) !void {
        const lanes = if (size <= 64) 64 else 128;
        const groups = heads / share;
        const root = 1 / @sqrt(@as(f64, size));
        // A segment that ends within a block, one of a single token, the rest.
        const borders = [_]usize{ 0, 37, 38, n };
        const seg = try b.memory.take([2]u32, n);
        for (borders[0..3], borders[1..]) |from, to| for (seg[from..to]) |*s| {
            s.* = .{ @intCast(from), @intCast(to) };
        };
        const segments = try b.d.take(n * 8);
        try b.d.put(segments, std.mem.sliceAsBytes(seg));
        // Lanes past the size are zero, as `sort` makes them.
        var in: [4][]f32 = undefined;
        var at: [4]u64 = undefined;
        for (&in, &at, [_]usize{ heads, groups, groups, heads }, [_]f64{ 3, 1, 1, 0.01 }, 0..) |*f, *a, count, big, i| {
            f.* = try b.memory.take(f32, count * n * lanes);
            const two = fine and i < 2;
            const h = try b.memory.take(u16, f.len * @as(usize, if (two) 2 else 1));
            for (0..count * n) |row| for (0..size) |l| {
                const own = row * lanes + l;
                const x: f32 = @floatCast((random.unit(10 + i, own) * 2 - 1) * big + @as(f64, if (two and l == 0) 60 else 0));
                h[own] = kernels.toBrain(x);
                f.*[own] = kernels.fromBrain(h[own]);
                if (!two) continue;
                h[f.len + own] = kernels.toBrain(x - f.*[own]);
                f.*[own] += kernels.fromBrain(h[f.len + own]);
            };
            a.* = try b.d.take(h.len * 2);
            try b.d.put(a.*, std.mem.sliceAsBytes(h));
        }
        const q, const k, const v, const dy = in;
        const all = heads * size;
        const few = groups * size;
        const y = try b.memory.take(f64, n * all);
        const log = try b.memory.take(f32, heads * n);
        const dq = try b.memory.take(f64, n * all);
        const dk = try b.memory.take(f64, n * few);
        const dv = try b.memory.take(f64, n * few);
        const about = try b.memory.take([2]f32, heads * n);
        const score = try b.memory.take(f64, n);
        for (0..heads) |h| for (0..n) |t| {
            const g = h / share;
            const from = if (all_see) 0 else seg[t][0];
            const end = if (all_see) n else t + 1;
            const row = (h * n + t) * lanes;
            var top: f64 = -1e30;
            for (from..end) |c| {
                score[c] = 0;
                for (0..size) |l| score[c] += @as(f64, q[row + l]) * k[(g * n + c) * lanes + l];
                score[c] *= root;
                top = @max(top, score[c]);
            }
            var sum: f64 = 0;
            for (score[from..end]) |*x| {
                x.* = @exp(x.* - top);
                sum += x.*;
            }
            log[h * n + t] = @floatCast(top + @log(sum));
            const out = y[(t * heads + h) * size ..][0..size];
            for (from..end) |c| for (out, 0..) |*o, l| {
                o.* += score[c] / sum * v[(g * n + c) * lanes + l];
            };
            var mean: f64 = 0;
            for (out, 0..) |o, l| mean += o * dy[row + l];
            // The mean is given wrong, more than rounding makes it; the way
            // back to queries puts it right.
            about[h * n + t] = .{ log[h * n + t], @floatCast(mean + 0.003) };
            for (from..end) |c| {
                const p = score[c] / sum;
                var pull: f64 = 0;
                for (0..size) |l| pull += @as(f64, dy[row + l]) * v[(g * n + c) * lanes + l];
                const d = p * (pull - mean) * root;
                for (0..size) |l| {
                    dq[(t * heads + h) * size + l] += d * k[(g * n + c) * lanes + l];
                    dk[(c * groups + g) * size + l] += d * q[row + l];
                    dv[(c * groups + g) * size + l] += p * dy[row + l];
                }
            }
        };
        const out = try b.d.take(n * all * 4);
        const logs = try b.d.take(heads * n * 4);
        const known = try b.d.take(heads * n * 8);
        try b.d.put(known, std.mem.sliceAsBytes(about));
        const outs = [3]u64{ try b.d.take(n * all * 4), try b.d.take(n * few * 4), try b.d.take(n * few * 4) };
        const blocks = teams.attentionBlocks(heads, n);
        var a = args(.{ at[0], at[1], at[2], out, logs, if (all_see) 0 else segments }, .{ n, heads, share, size, @intFromBool(all_see), @intFromBool(fine) }, .{root});
        try b.d.team(if (lanes == 64) .attend_64 else .attend_128, blocks, 0, a);
        a.p = .{ at[0], at[1], at[2], at[3], known, a.p[5], outs[0], 0 };
        try b.d.team(if (lanes == 64) .queries_back_64 else .queries_back_128, blocks, 0, a);
        a.p[6] = outs[1];
        a.p[7] = outs[2];
        try b.d.team(if (lanes == 64) .keys_back_64 else .keys_back_128, teams.attentionBlocks(groups, n), 0, a);
        // The shares are 16 bit between two products.
        try b.compare("attention", try b.back(out, n * all), try b.narrow(y), 4e-3);
        try b.compare("attention, log of the sums", try b.back(logs, heads * n), log, 1e-5);
        try b.compare("attention, back to queries", try b.back(outs[0], n * all), try b.narrow(dq), 4e-3);
        try b.compare("attention, back to keys", try b.back(outs[1], n * few), try b.narrow(dk), 4e-3);
        try b.compare("attention, back to values", try b.back(outs[2], n * few), try b.narrow(dv), 4e-3);
    }
    fn narrow(b: *Bench, x: []const f64) ![]f32 {
        const out = try b.memory.take(f32, x.len);
        for (out, x) |*o, v| o.* = @floatCast(v);
        return out;
    }

    /// Norms, the gate, 4-bit weights.
    fn layers(b: *Bench) !void {
        const n = 9;
        const w = 64;
        const d = &b.d;
        const x = try b.reals(20, n * w, 2);
        const gain = try b.reals(21, w, 1.5);
        const dy = try b.reals(22, n * w, 0.3);
        const rms = try d.take(n * 4);
        const along = try d.take(n * 4);
        const y = try d.take(n * w * 4);
        const dx = try b.reals(23, n * w, 0.1);
        const dgain = try b.reals(24, w, 0.1);
        const eps: f32 = 1e-5;
        try d.run(.rms, n, args(.{ x.at, rms }, .{w}, .{eps}));
        try d.run(.scaled, n * w, args(.{ x.at, rms, gain.at, y }, .{ w, 0, w }, .{}));
        try d.run(.along, n, args(.{ x.at, rms, gain.at, dy.at, along }, .{w}, .{}));
        try d.run(.norm_back, n * w, args(.{ x.at, rms, gain.at, dy.at, along, dx.at }, .{ w, 1 }, .{}));
        try d.run(.gain_sum, w, args(.{ x.at, rms, dy.at, dgain.at }, .{ w, n }, .{}));
        const want = try b.memory.take(f32, n * w);
        for (0..n) |r| {
            M.norm(x.f[r * w ..][0..w], gain.f, eps, want[r * w ..][0..w]);
            M.normBack(x.f[r * w ..][0..w], gain.f, eps, dy.f[r * w ..][0..w], dx.f[r * w ..][0..w], dgain.f);
        }
        try b.compare("norm", try b.back(y, n * w), want, 1e-6);
        try b.compare("norm, back", try b.back(dx.at, n * w), dx.f, 1e-6);
        try b.compare("norm, back to the gain", try b.back(dgain.at, w), dgain.f, 1e-6);

        const line = 80;
        const wide_in = [2]u64{ try d.take(n * line * 2), try d.take(n * line * 2) };
        const narrow_out = [3]u64{ try d.take(n * line * 2), try d.take(n * line * 2), try d.take(n * line * 2) };
        const g = try b.halves(26, n, w, 3);
        const u16s = try b.halves(27, n, w, 3);
        // Lines of 80: the width and zeros.
        for ([2]u64{ g.at, u16s.at }, wide_in) |from, to| for (0..n) |r| {
            var row: [line]u16 = @splat(0);
            try d.get(std.mem.sliceAsBytes(row[0..w]), from + r * w * 2);
            try d.put(to + r * line * 2, std.mem.sliceAsBytes(&row));
        };
        try d.run(.gate, n * line, args(.{ wide_in[0], wide_in[1], narrow_out[0] }, .{}, .{}));
        try d.run(.gate_back, n * line, args(.{ wide_in[0], wide_in[1], dy.at, narrow_out[1], narrow_out[2] }, .{ w, line }, .{}));
        const z = try b.memory.take(f32, n * w * 3);
        const got = try b.memory.take(f32, n * w * 3);
        M.gate(g.f, u16s.f, z[0 .. n * w]);
        M.gateBack(g.f, u16s.f, dy.f, z[n * w ..][0 .. n * w], z[n * w * 2 ..]);
        const h = try b.memory.take(u16, n * line);
        for (narrow_out, 0..) |from, i| {
            try d.get(std.mem.sliceAsBytes(h), from);
            for (0..n) |r| for (0..line) |c| {
                if (c < w) got[(i * n + r) * w + c] = kernels.fromBrain(h[r * line + c]) else try std.testing.expectEqual(0, h[r * line + c]);
            };
        }
        for ([_][]const u8{ "gate", "gate, back to g", "gate, back to u" }, 0..) |name, i| try b.compare(name, got[i * n * w ..][0 .. n * w], z[i * n * w ..][0 .. n * w], 4e-3);
        // Without a u the gate is GELU by tanh.
        try d.run(.gate, n * line, args(.{ wide_in[0], 0, narrow_out[0] }, .{}, .{}));
        try d.run(.gate_back, n * line, args(.{ wide_in[0], 0, dy.at, narrow_out[1], 0 }, .{ w, line }, .{}));
        for (g.f, dy.f, z[0 .. n * w], z[n * w ..][0 .. n * w]) |v, pull, *o, *back_| {
            const u = @sqrt(2.0 / std.math.pi) * (v + 0.044715 * v * v * v);
            const high_ = std.math.tanh(u);
            o.* = 0.5 * v * (1 + high_);
            back_.* = pull * (0.5 * (1 + high_) + 0.5 * v * (1 - high_ * high_) * @sqrt(2.0 / std.math.pi) * (1 + 3 * 0.044715 * v * v));
        }
        for (narrow_out[0..2], 0..) |from, i| {
            try d.get(std.mem.sliceAsBytes(h), from);
            for (0..n) |r| for (0..line) |c| {
                if (c < w) got[(i * n + r) * w + c] = kernels.fromBrain(h[r * line + c]) else try std.testing.expectEqual(0, h[r * line + c]);
            };
        }
        for ([_][]const u8{ "gelu", "gelu, back" }, 0..) |name, i| try b.compare(name, got[i * n * w ..][0 .. n * w], z[i * n * w ..][0 .. n * w], 4e-3);

        // The other curve.
        try d.run(.gate, n * line, args(.{ wide_in[0], wide_in[1], narrow_out[0] }, .{1}, .{}));
        try d.run(.gate_back, n * line, args(.{ wide_in[0], wide_in[1], dy.at, narrow_out[1], narrow_out[2] }, .{ w, line, 0, 1 }, .{}));
        M.gateBy(.gelu, g.f, u16s.f, z[0 .. n * w]);
        M.gateBackBy(.gelu, g.f, u16s.f, dy.f, z[n * w ..][0 .. n * w], z[n * w * 2 ..]);
        for (narrow_out, 0..) |from_there, i| {
            try d.get(std.mem.sliceAsBytes(h), from_there);
            for (0..n) |r| for (0..w) |c| {
                got[(i * n + r) * w + c] = kernels.fromBrain(h[r * line + c]);
            };
        }
        for ([_][]const u8{ "gelu gate", "gelu gate, back to g", "gelu gate, back to u" }, 0..) |name, i| try b.compare(name, got[i * n * w ..][0 .. n * w], z[i * n * w ..][0 .. n * w], 4e-3);
        // Numbers kept within bounds, and the pull on them.
        const free = try b.reals(28, n * w, 9);
        const pull = try b.halves(29, n, w, 1);
        try d.run(.bound, n * w, args(.{free.at}, .{}, .{ 0.5, 3 }));
        for (free.f) |*x_one| x_one.* = 3 * std.math.tanh(x_one.* * 0.5 / 3) / 0.5;
        try b.compare("bounds", try b.back(free.at, n * w), free.f, 1e-5);
        try d.run(.bound_back, n * w, args(.{ free.at, pull.at }, .{}, .{7}));
        try d.get(std.mem.sliceAsBytes(h[0 .. n * w]), pull.at);
        for (got[0 .. n * w], h[0 .. n * w], pull.f, free.f) |*o, x16, *p, y_one| {
            o.* = kernels.fromBrain(x16);
            p.* *= 1 - (y_one / 7) * (y_one / 7);
        }
        try b.compare("bounds, back", got[0 .. n * w], pull.f, 4e-3);

        const small = try b.memory.take(u8, n * w / 32 * 18);
        const from = try d.take(small.len);
        for (0..n) |r| {
            const bytes = small[r * w / 32 * 18 ..][0 .. w / 32 * 18];
            try quantize.encodeRow(.q4_0, x.f[r * w ..][0..w], bytes, null, null);
            model.unpackRow(.q4_0, bytes, @as([]f32, want[r * w ..][0..w]));
        }
        try d.put(from, small);
        try d.run(.widen, n * w / 8, args(.{ from, narrow_out[0] }, .{}, .{}));
        try d.get(std.mem.sliceAsBytes(h[0 .. n * w]), narrow_out[0]);
        for (h[0 .. n * w], want, got[0 .. n * w]) |x16, *o, *v| {
            o.* = kernels.fromBrain(kernels.toBrain(o.*));
            v.* = kernels.fromBrain(x16);
        }
        try b.compare("weights of 4 bits", got[0 .. n * w], want, 0);

        // Rounding for practice: as it is packed and unpacked.
        const h2 = try b.memory.take(u16, n * w);
        const own = try b.memory.take(f32, n * w);
        const base_at = try d.take(n * w * 2);
        for (h2, x.f[0 .. n * w]) |*o, v| o.* = kernels.toBrain(v);
        try d.put(base_at, std.mem.sliceAsBytes(h2));
        const added = try b.reals(77, n * w, 0.3);
        const out = try d.take(n * w * 2);
        const bytes = try b.memory.take(u8, n * w / 32 * 34);
        for ([_]quantize.Type{ .q4_0, .q8_0 }) |kind| for ([_]bool{ false, true }) |halves_in| for ([_]bool{ false, true }) |more| {
            for (own, h2, x.f[0 .. n * w], added.f) |*o, half, v, a| o.* = (if (halves_in) kernels.fromBrain(half) else v) + if (more) a else 0;
            const all = bytes[0 .. n * w / 32 * kind.blockBytes()];
            try quantize.encodeRow(kind, own, all, null, null);
            try quantize.decodeRow(kind, all, own);
            for (own) |*o| o.* = kernels.fromBrain(kernels.toBrain(o.*));
            const type_of: kernels.Type = if (halves_in) .bf16 else .f32;
            const bits: u32 = if (kind == .q4_0) 4 else 8;
            try d.run(.practise, n * w / 32, args(.{ if (halves_in) base_at else x.at, if (more) added.at else 0, out }, .{ @backingInt(type_of), bits }, .{}));
            try d.get(std.mem.sliceAsBytes(h[0 .. n * w]), out);
            for (got[0 .. n * w], h[0 .. n * w]) |*o, v| o.* = kernels.fromBrain(v);
            try b.compare(if (bits == 4) "practising 4 bits" else "practising 8 bits", got[0 .. n * w], own, 1e-6);
        };
        // The kinds of safetensors, with every way to have a scale.
        const parts = try d.take(n * w / 4 + 16);
        const scales = try d.take(n * w / 4 + 16);
        const top = try d.take(4);
        for (std.enums.values(@import("practise.sig").Format)) |f| if (f.kind()) |k| {
            if (w % f.group() != 0) continue;
            var most: f32 = 0;
            for (own, x.f[0 .. n * w], added.f) |*o, v, a| {
                o.* = v + a;
                most = @max(most, @abs(o.*));
            }
            const how = f.row(most);
            for (0..n) |r| try how.round(f32, own[r * w ..][0..w]);
            for (own) |*o| o.* = kernels.fromBrain(kernels.toBrain(o.*));
            try d.put(top, std.mem.asBytes(&most));
            const group: usize = if (k.group()) |numbers| numbers / 16 else w / 16;
            const way: u32 = switch (k.scales()) {
                .number => 1,
                .fp8 => 2,
                .power => 3,
            };
            const codes: u32 = switch (k.codes()) {
                .fp8 => 0,
                .int8, .packed8 => 1,
                .packed4 => 2,
                .fp4 => 3,
            };
            const kind = @backingInt(kernels.Type.f32);
            try d.run(.peaks, n * w / 16, args(.{ x.at, added.at, parts }, .{kind}, .{}));
            try d.run(.spans, n * w / 16 / group, args(.{ parts, scales, top }, .{ group, way }, .{k.codes().most()}));
            try d.run(.squeeze, n * w / 16, args(.{ x.at, added.at, scales, out }, .{ kind, group, codes }, .{}));
            try d.get(std.mem.sliceAsBytes(h[0 .. n * w]), out);
            for (got[0 .. n * w], h[0 .. n * w]) |*o, v| o.* = kernels.fromBrain(v);
            try b.compare(f.word(), got[0 .. n * w], own, 1e-6);
        };
    }

    fn words(b: *Bench) !void {
        const n = 3;
        const vocab = 1003;
        const line = lineOf(vocab);
        const d = &b.d;
        const x = try b.reals(30, n * line, 6);
        const right = [n]u32{ 0, 517, vocab - 1 };
        const rights = try d.take(n * 4);
        try d.put(rights, std.mem.sliceAsBytes(&right));
        const losses = try d.take(n * 4);
        const pull = try d.take(n * line * 2);
        const h = try b.memory.take(u16, n * line);
        const got = try b.memory.take(f32, n * vocab);
        const want = try b.memory.take(f32, n * vocab);
        const other = try b.reals(31, n * line, 6);
        for ([_]f32{ 0, 0.1, 0, 0.1 }, [_]f32{ 0, 0, 1, 0.4 }) |smooth, share| {
            try d.team(.words, n, 0, args(.{ x.at, rights, losses, pull, 0, if (share > 0) other.at else 0 }, .{ vocab, line }, .{ 0.25, smooth, share }));
            try d.get(std.mem.sliceAsBytes(h), pull);
            var loss: [n]f32 = undefined;
            for (0..n) |r| {
                const row = want[r * vocab ..][0..vocab];
                @memcpy(row, x.f[r * line ..][0..vocab]);
                var total: f64 = 0;
                for (row) |v| total += v;
                const top = M.softmax(row);
                const theirs = try b.memory.take(f32, vocab);
                @memcpy(theirs, other.f[r * line ..][0..vocab]);
                const peak = M.softmax(theirs);
                var far: f64 = 0;
                for (theirs, 0..) |p, i| far += @as(f64, p) * ((@as(f64, other.f[r * line + i]) - peak) - (@as(f64, x.f[r * line + i]) - top));
                const usual = (1 - smooth) * (top - x.f[r * line + right[r]]) + smooth * (top - @as(f32, @floatCast(total / vocab)));
                loss[r] = (1 - share) * usual + share * @as(f32, @floatCast(far));
                for (row, theirs) |*v, p| v.* = (v.* - (1 - share) * smooth / vocab - share * p) * 0.25;
                row[right[r]] -= (1 - share) * (1 - smooth) * 0.25;
                for (got[r * vocab ..][0..vocab], h[r * line ..][0..vocab]) |*g, v| g.* = kernels.fromBrain(v);
            }
            try b.compare("loss", try b.back(losses, n), &loss, if (share > 0) 1e-5 else 2e-6);
            try b.compare("loss, back", got, want, 4e-3);
        }
    }

    /// Layers with a state: the short sums, and the rule with all around it.
    fn stateRule(b: *Bench) !void {
        const s: delta.Shape = .{ .keys = 2, .key = 19, .values = 4, .value = 48, .kernel = 4 };
        const n = 75;
        const d = &b.d;
        const all = comptime s.mixed();
        const seen = comptime s.out();
        const line = lineOf(all);
        const rows = 2 * s.keys;
        const parts = [_]model.Segment{ .{ .start = 0, .end = 40 }, .{ .start = 40, .end = 41 }, .{ .start = 41, .end = n } };
        const seg = try b.memory.take([2]u32, n);
        for (parts) |p| for (seg[p.start..p.end]) |*o| {
            o.* = .{ p.start, p.end };
        };
        const segments = try d.take(n * 8);
        try d.put(segments, std.mem.sliceAsBytes(seg));

        const x16 = try b.halves(90, n, all, 2);
        const x = try b.memory.take(f32, n * all);
        for (0..n) |r| @memcpy(x[r * all ..][0..all], x16.f[r * line ..][0..all]);
        const sums = try b.reals(91, all * s.kernel, 0.7);
        const summed = try b.memory.take(f32, n * all);
        const Sums = delta.Sums(f32);
        var short: Sums = .{ .sums = sums.f, .kernel = s.kernel, .channels = all, .segments = &parts, .x = x, .out = summed };
        for (0..Sums.parts(all)) |i| short.run(i);
        const summed_at = try d.take(n * all * 4);
        var a = args(.{ x16.at, sums.at, segments, summed_at }, .{ all, s.kernel, line }, .{});
        try d.run(.short, n * all, a);
        try b.compare("short sums", try b.back(summed_at, n * all), summed, 1e-6);
        const pull = try b.reals(92, n * all, 0.5);
        const back_to = try b.memory.take(f32, n * all);
        @memset(back_to, 0);
        short.out = pull.f;
        short.back = back_to;
        for (0..Sums.parts(all)) |i| short.run(i);
        a.p[3] = pull.at;
        try d.run(.short_pull, n * all, a);
        const out16 = try d.take(n * line * 2);
        try d.run(.short_back, n * line, args(.{ pull.at, sums.at, segments, out16 }, .{ all, s.kernel, line }, .{}));
        const h = try b.memory.take(u16, n * line);
        try d.get(std.mem.sliceAsBytes(h), out16);
        const got = try b.memory.take(f32, n * all);
        for (0..n) |r| for (0..line) |c| {
            if (c < all) got[r * all + c] = kernels.fromBrain(h[r * line + c]) else try std.testing.expectEqual(0, h[r * line + c]);
        };
        try b.compare("short sums, back", got, back_to, 4e-3);

        // The rule, from the same numbers on both sides.
        try d.put(summed_at, std.mem.sliceAsBytes(summed));
        const forget = try b.reals(93, n * s.values, 2);
        const write = try b.reals(94, n * s.values, 2);
        const rate = try b.reals(95, s.values, 1);
        const offset = try b.reals(96, s.values, 1);
        const dy = try b.reals(97, n * seen, 0.3);
        const y = try b.memory.take(f32, n * seen);
        const d_mixed = try b.memory.take(f32, n * all);
        const d_a = try b.memory.take(f32, n * s.values);
        const d_b = try b.memory.take(f32, n * s.values);
        for ([_][]f32{ d_mixed, d_a, d_b }) |o| @memset(o, 0);
        const own = try b.memory.take(f32, n * s.values * 2 * s.key);
        const Rule = delta.Rule(f32);
        const still: delta.Still(f32) = .{ .sums = sums.f, .rate = rate.f, .step = offset.f, .gain = &.{} };
        const room = try b.memory.take(f32, s.values * Rule.roomFor(&s, n));
        for (parts) |p| {
            const first: usize = p.start;
            var rule: Rule = .{ .s = &s, .still = &still, .n = p.end - p.start, .mixed = summed[first * all ..], .a = forget.f[first * s.values ..], .b = write.f[first * s.values ..], .y = y[first * seen ..], .room = room };
            for (0..s.values) |i| rule.run(i);
            rule.back = .{ .dy = dy.f[first * seen ..], .mixed = d_mixed[first * all ..], .a = d_a[first * s.values ..], .b = d_b[first * s.values ..], .own = own };
            for (0..s.values) |i| rule.run(i);
            for (0..rule.n) |i| rule.fold(i);
        }
        const blocks = teams.stillBlocks(s.values, s.value);
        const slices = teams.stillSlices(s.value);
        const by = try d.take(n * rows * 4);
        const along = try d.take(n * rows * 4);
        const units = try d.take(n * rows * teams.still_keys * 4);
        const d_units = try d.take(n * rows * teams.still_keys * 4);
        const rates = try d.take(n * s.values * 8);
        const y_at = try d.take(n * seen * 4);
        const states_at = try d.take(teams.stillBytes(blocks, n));
        const pulls = try d.take(teams.stillPulls(blocks, n));
        const d_at = try d.take(n * all * 4);
        const sizes = .{ s.key, rows, all, n, rows * s.key };
        const root = .{1 / @sqrt(@as(f64, s.key))};
        const own_sizes = .{ n, s.keys, s.values, s.value, all, rows * s.key };
        try d.run(.unit_lengths, n * rows, args(.{ summed_at, by }, sizes, root));
        try d.run(.units, n * rows * teams.still_keys, args(.{ summed_at, by, units }, sizes, root));
        try d.run(.rates, n * s.values, args(.{ forget.at, write.at, rate.at, offset.at, rates }, .{ s.values, n }, .{}));
        try d.team(.still, blocks, 0, args(.{ units, summed_at, rates, y_at, segments, states_at }, own_sizes, .{}));
        try b.compare("the rule of states", try b.back(y_at, n * seen), y, 1e-5);
        try d.team(.still_back, blocks, 0, args(.{ units, summed_at, rates, dy.at, segments, states_at, pulls, d_at }, own_sizes, .{}));
        try d.run(.unit_sums, n * rows * teams.still_keys, args(.{ pulls, d_units }, .{ rows, s.values, slices, n }, .{}));
        try d.run(.unit_along, n * rows, args(.{ summed_at, by, d_units, along }, sizes, root));
        try d.run(.unit_back, n * rows * s.key, args(.{ summed_at, by, d_units, along, d_at }, sizes, root));
        try b.compare("the rule, back to queries, keys and values", try b.back(d_at, n * all), d_mixed, 1e-4);
        const thin = lineOf(s.values);
        const small = [2]u64{ try d.take(n * thin * 2), try d.take(n * thin * 2) };
        try d.run(.rates_back, n * thin, args(.{ forget.at, rate.at, offset.at, rates, pulls + 8 * teams.still_keys * blocks * n, small[0], small[1] }, .{ s.values, n, slices, thin }, .{}));
        for (small, [_][]f32{ d_a, d_b }, [_][]const u8{ "the rule, back to forgetting", "the rule, back to writing" }) |from, want, name| {
            try d.get(std.mem.sliceAsBytes(h[0 .. n * thin]), from);
            for (0..n) |r| for (0..s.values) |c| {
                got[r * s.values + c] = kernels.fromBrain(h[r * thin + c]);
            };
            try b.compare(name, got[0 .. n * s.values], want, 4e-3);
        }
    }

    /// Attention by the matrix of all scores, against the threads' way.
    fn tables(b: *Bench) !void {
        const n = 131;
        const size = 32;
        const lanes = 64;
        const d = &b.d;
        const thin = lineOf(n);
        const seg = try b.memory.take([2]u32, n);
        for (seg, 0..) |*o, i| o.* = if (i < 37) .{ 0, 37 } else .{ 37, n };
        const segments = try d.take(n * 8);
        try d.put(segments, std.mem.sliceAsBytes(seg));
        var in: [4]u64 = undefined;
        for (&in, [_]f64{ 3, 1, 1, 0.01 }, 0..) |*o, big, i| {
            const f = try b.memory.take(u16, n * lanes);
            for (f, 0..) |*x, j| x.* = if (j % lanes < size) kernels.toBrain(@floatCast((random.unit(110 + i, j) * 2 - 1) * big)) else 0;
            o.* = try d.take(n * lanes * 2);
            try d.put(o.*, std.mem.sliceAsBytes(f));
        }
        const q, const k, const v, const dy = in;
        const root = .{1 / @sqrt(@as(f64, size))};
        const seen = try d.take(n * size * 4);
        const log = try d.take(n * 4);
        const known = try d.take(n * 8);
        var outs: [3]u64 = undefined;
        for (&outs) |*o| o.* = try d.take(n * size * 4);
        const blocks = teams.attentionBlocks(1, n);
        var a = args(.{ q, k, v, seen, log, segments }, .{ n, 1, 1, size }, root);
        try d.team(.attend_64, blocks, 0, a);
        const wide = [2]u64{ try d.take(n * n * 4), try d.take(n * n * 4) };
        const half = [2]u64{ try d.take(n * thin * 2), try d.take(n * thin * 2) };
        const top = try d.take(n * 4);
        const mean = try d.take(n * 4);
        const got = try d.take(n * size * 4);
        const Lay = struct {
            fn of(x: u64, x_line: usize, w: u64, w_line: usize, out: u64, cols: usize) card.Args {
                return args(.{ x, w, out }, .{ @as(usize, if (cols == n) size else n), cols, n, x_line, w_line, cols, 2, 0 }, .{1});
            }
        };
        try d.team(.product, teams.productBlocks(n, n), 0, Lay.of(q, lanes, k, lanes, wide[0], n));
        try d.run(.tops, n, args(.{ wide[0], segments, top }, .{n}, root));
        try b.compare("wide attention, log of the sums", try b.back(top, n), try b.back(log, n), 1e-5);
        try d.run(.shares, n * thin, args(.{ wide[0], segments, top, half[0] }, .{ n, thin }, root));
        try d.team(.product_back, teams.productBlocks(size, n), 0, Lay.of(half[0], thin, v, lanes, got, size));
        try b.compare("wide attention", try b.back(got, n * size), try b.back(seen, n * size), 6e-3);
        try d.team(.product, teams.productBlocks(n, n), 0, Lay.of(dy, lanes, v, lanes, wide[1], n));
        try d.run(.pull_means, n, args(.{ wide[0], segments, top, wide[1], mean }, .{n}, root));
        const about = try b.memory.take([2]f32, n);
        for (about, try b.back(top, n), try b.back(mean, n)) |*o, x, y| o.* = .{ x, y };
        try d.put(known, std.mem.sliceAsBytes(about));
        a.p = .{ q, k, v, dy, known, segments, outs[0], 0 };
        try d.team(.queries_back_64, blocks, 0, a);
        a.p[6] = outs[1];
        a.p[7] = outs[2];
        try d.team(.keys_back_64, blocks, 0, a);
        try d.run(.score_pulls, n * thin, args(.{ wide[0], segments, top, wide[1], mean, half[1] }, .{ n, thin }, root));
        try d.team(.product_back, teams.productBlocks(size, n), 0, Lay.of(half[1], thin, k, lanes, got, size));
        try b.compare("wide attention, back to queries", try b.back(got, n * size), try b.back(outs[0], n * size), 1e-2);
        try d.team(.product_grad, teams.productBlocks(size, n), 0, Lay.of(half[1], thin, q, lanes, got, size));
        try b.compare("wide attention, back to keys", try b.back(got, n * size), try b.back(outs[1], n * size), 1e-2);
        try d.team(.product_grad, teams.productBlocks(size, n), 0, Lay.of(half[0], thin, dy, lanes, got, size));
        try b.compare("wide attention, back to values", try b.back(got, n * size), try b.back(outs[2], n * size), 1e-2);
    }

    /// Each optimizer, several steps.
    fn steps(b: *Bench) !void {
        const n = 256 * 5 + 77;
        const d = &b.d;
        for ([_]optimizer.Kind{ .full, .eight, .lion }) |kind| {
            const w = try b.reals(40, n, 1);
            var s = try optimizer.State.init(kind, b.memory, n);
            const at = [6]u64{ w.at, try d.take(n * 4), try d.take(n * 4), try d.take(n * 4), try d.take(n * 4), try d.take(n * 4) };
            for (at[2..]) |x| try d.zero(x, n * 4);
            for (1..5) |step| {
                const g = try b.reals(40 + step, n, 0.01);
                const how: optimizer.How = .{ .step = step, .rate = 0.01, .decay = 0.1, .beta1 = 0.9, .beta2 = 0.999, .scale = 0.5, .seed = 3 };
                s.update(b.pool, w.f, g.f, &how, 7);
                const c = how.numbers(kind);
                const key = how.keyFor(7);
                const a = args(.{ at[0], g.at, at[2], at[3], at[4], at[5] }, .{ n, lower(key), upper(key) }, .{ c.b1, c.b2, c.n1, c.n2, c.size, c.root, c.keep, c.eps, c.scale });
                // Nothing to do is not a start that the driver refuses.
                try d.run(.adam, 0, a);
                for ([_]teams.Team{ .adam8, .lion8, .moment8 }) |which| try d.team(which, 0, 1 << 12, a);
                if (kind == .full) try d.run(.adam, n, a) else if (kind == .eight) try d.team(.adam8, (n + 255) / 256, 0, a) else try d.team(.lion8, (n + 255) / 256, 0, a);
            }
            const name = if (kind == .full) "AdamW" else if (kind == .eight) "AdamW in 8 bits" else "Lion in 8 bits";
            try b.compare(name, try b.back(at[0], n), w.f, 1e-6);
            if (kind == .full) {
                try b.compare("AdamW, its memory", try b.back(at[3], n), s.v, 1e-6);
                continue;
            }
            const codes = try b.memory.take(u8, n);
            var others: usize = 0;
            if (kind == .eight) {
                try d.get(codes, at[3]);
                for (codes, s.v8) |x, y| others += @intFromBool(x != y);
            }
            try d.get(codes, at[2]);
            for (codes, s.m8) |x, y| others += @intFromBool(x != @as(u8, @bitCast(y)));
            if (b.print) std.debug.print("  {s}: {d} of {d} codes differ\n", .{ name, others, @as(usize, if (kind == .eight) 2 * n else n) });
            if (others > n / 500) b.failed = true;
            if (others > n / 500 and !b.print) return error.OtherResult;
        }
    }

    // ── Whole models ────────────────────────────────────────────────────

    const long = struct {
        const n = 200;
        var tokens: [n]u32 = undefined;
        var targets: [n]i32 = undefined;
        const line: model.Line = .{ .tokens = &tokens, .targets = &targets, .segments = &.{ .{ .start = 0, .end = 70 }, .{ .start = 70, .end = 71 }, .{ .start = 71, .end = n } } };
    };
    const cases = cases: {
        var qwen = model_test.base;
        qwen.qk_norm = true;
        qwen.groups = 1;
        var qwen_tied = qwen;
        qwen_tied.tied = true;
        var tied = model_test.base;
        tied.tied = true;
        const big: model.Shape = .{ .vocab = 300, .width = 72, .layers = 2, .heads = 2, .groups = 1, .head = 64, .inner = 136, .eps = 1e-6 };
        var wide = big;
        wide.head = 128;
        wide.width = 64;
        wide.inner = 160;
        wide.qk_norm = true;
        var beside_wide = model_test.base;
        beside_wide.head = 128;
        beside_wide.groups = 1;
        const mixed: model.Shape = .{ .vocab = 40, .width = 32, .layers = 3, .heads = 4, .groups = 2, .head = 16, .inner = 64, .eps = 1e-3, .qk_norm = true, .gated = true, .delta = .{ .keys = 2, .key = 8, .values = 4, .value = 16, .kernel = 4 } };
        // What a state gives can be close to nothing. Its norm then makes the
        // pull up to 1 / sqrt(eps) times larger, and with it what 16 bits
        // round: with a small eps the gradients say little about the rest.
        var mixed_steep = mixed;
        mixed_steep.eps = 1e-6;
        var mixed_long = mixed;
        mixed_long.vocab = 300;
        mixed_long.heads = 2;
        mixed_long.groups = 1;
        mixed_long.head = 256;
        mixed_long.delta = .{ .keys = 2, .key = 128, .values = 2, .value = 48, .kernel = 4 };
        var gemma = model_test.bent;
        gemma.qk_norm = true;
        gemma.look_cap = 0;
        gemma.score_cap = 0;
        gemma.head = 256;
        gemma.groups = 1;
        var gemma_long = big;
        gemma_long.tied = true;
        gemma_long.bend = .gelu;
        gemma_long.window = 100;
        break :cases [_]struct { []const u8, model_test.Case }{
            .{ "Llama, all weights", .{ .shape = model_test.base } },
            .{ "Qwen2, biases, one table, nothing recomputed", .{ .shape = tied, .bias = true, .recompute = .off } },
            .{ "Llama, the work of two layers kept", .{ .shape = model_test.base, .kept = 2 } },
            .{ "Qwen3, smoothing", .{ .shape = qwen, .learn = .{ .scale = 0.2, .smoothing = 0.1 } } },
            .{ "all weights with noise", .{ .shape = model_test.base, .learn = .{ .scale = 1, .noise = 5, .key = 3 } } },
            .{ "adapters, dropout, noise, 4 bits", .{ .shape = qwen, .full = false, .adapter = true, .small = true, .learn = .{ .scale = 0.2, .dropout = 0.3, .noise = 5, .key = 9 } } },
            .{ "adapters, 8 bits, two layers wait in RAM", .{ .shape = qwen, .full = false, .adapter = true, .eight = true, .away = 2 } },
            .{ "adapters, all layers wait in RAM", .{ .shape = qwen, .full = false, .adapter = true, .small = true, .away = 3 } },
            .{ "adapters, two layers wait in RAM, two kept", .{ .shape = model_test.base, .full = false, .adapter = true, .away = 2, .kept = 2 } },
            .{ "DoRA, dropout, 4 bits, inputs in RAM", .{ .shape = qwen, .full = false, .adapter = true, .dora = true, .small = true, .inputs_away = true, .learn = .{ .scale = 0.2, .dropout = 0.2, .key = 4 } } },
            .{ "DoRA, layers and inputs in RAM", .{ .shape = model_test.base, .full = false, .adapter = true, .dora = true, .away = 3, .inputs_away = true, .kept = 2 } },
            .{ "words weighed by their losses", .{ .shape = model_test.base, .judged = true, .learn = .{ .scale = 1 } } },
            .{ "vectors, all weights", .{ .shape = qwen_tied, .vectors = true } },
            .{ "vectors read in the pass, all weights", .{ .shape = qwen, .vectors = true, .read = true } },
            .{ "vectors read in the pass, adapters, dropout, 4 bits", .{ .shape = qwen_tied, .full = false, .adapter = true, .small = true, .vectors = true, .read = true, .learn = .{ .scale = 1, .dropout = 0.2, .key = 5 } } },
            .{ "vectors, adapters, dropout, 4 bits, inputs in RAM", .{ .shape = qwen, .full = false, .adapter = true, .small = true, .vectors = true, .inputs_away = true, .learn = .{ .scale = 1, .dropout = 0.2, .key = 5 } } },
            .{ "rows that are given instead of words, adapters", .{ .shape = model_test.base, .full = false, .adapter = true, .given = true, .kept = 2 } },
            .{ "texts side by side, adapters, dropout", .{ .shape = model_test.base, .full = false, .adapter = true, .beside = true, .learn = .{ .scale = 0.2, .dropout = 0.2, .key = 7 } } },
            .{ "texts side by side, read in the pass, wide heads", .{ .shape = beside_wide, .full = false, .adapter = true, .beside = true, .vectors = true, .read = true } },
            .{ "adapters beside trained weights", .{ .shape = model_test.base, .adapter = true } },
            .{ "following another model", .{ .shape = qwen, .follow = 0.4, .learn = .{ .scale = 0.2, .smoothing = 0.1 } } },
            .{ "practising 4 bits, all weights", .{ .shape = model_test.base, .practise = .q4_0 } },
            .{ "practising 4 bits, adapters, following", .{ .shape = qwen, .full = false, .adapter = true, .practise = .q4_0, .follow = 1, .away = 2 } },
            .{ "practising FP8, all weights", .{ .shape = model_test.base, .practise = .fp8 } },
            .{ "practising whole numbers in rows, adapters", .{ .shape = qwen, .full = false, .adapter = true, .practise = .int8, .away = 2 } },
            .{ "practising NVFP4, all weights", .{ .shape = model_test.base, .practise = .nvfp4 } },
            .{ "practising NVFP4, adapters, layers in RAM", .{ .shape = model_test.base, .full = false, .adapter = true, .practise = .nvfp4, .away = 2 } },
            .{ "practising MXFP4, adapters", .{ .shape = model_test.base, .full = false, .adapter = true, .practise = .mxfp4 } },
            .{ "practising MXFP8, all weights", .{ .shape = model_test.base, .practise = .mxfp8 } },
            .{ "practising 8 bits, DoRA", .{ .shape = model_test.base, .full = false, .adapter = true, .dora = true, .practise = .q8_0 } },
            .{ "Qwen3.5, all weights", .{ .shape = mixed } },
            .{ "Qwen3.5, adapters, dropout, 4 bits, the work of two layers kept", .{ .shape = mixed, .full = false, .adapter = true, .small = true, .kept = 2, .learn = .{ .scale = 0.2, .dropout = 0.2, .key = 5 } } },
            .{ "Qwen3.5, DoRA, layers in RAM, all kept", .{ .shape = mixed, .full = false, .adapter = true, .dora = true, .away = 3, .recompute = .off } },
            .{ "Qwen3.5, eyes that stay as they are", .{ .shape = mixed, .full = false, .adapter = true, .eyes = .frozen } },
            .{ "Qwen3.5, eyes that learn", .{ .shape = mixed, .full = false, .adapter = true, .eyes = .adapter, .learn = .{ .scale = 0.2, .dropout = 0.2, .key = 6 } } },
            .{ "Qwen3.5, only the eyes learn", .{ .shape = mixed, .full = false, .eyes = .adapter } },
            .{ "Qwen3.5, long lines, wide heads", .{ .shape = mixed_long, .full = false, .adapter = true, .most = long.n } },
            .{ "Qwen3.5, all weights, a small eps", .{ .shape = mixed_steep } },
            .{ "experts, all weights", .{ .shape = model_test.crowd } },
            .{ "experts, all weights, the work of all layers kept", .{ .shape = model_test.granite, .recompute = .off, .learn = .{ .scale = 0.2, .smoothing = 0.1 } } },
            .{ "adapters on experts of a rank of their own, dropout, 4 bits, two layers in RAM", .{ .shape = model_test.crowd, .full = false, .adapter = true, .small = true, .away = 2, .learn = .{ .scale = 0.2, .dropout = 0.2, .key = 5 } } },
            .{ "DoRA on experts", .{ .shape = model_test.granite, .full = false, .adapter = true, .dora = true } },
            .{ "practising 4 bits, experts", .{ .shape = model_test.crowd, .full = false, .adapter = true, .practise = .q4_0 } },
            .{ "Gemma 2, all weights", .{ .shape = model_test.bent, .after = true } },
            .{ "Gemma 2, adapters, 4 bits, following", .{ .shape = model_test.bent, .after = true, .full = false, .adapter = true, .small = true, .follow = 0.4 } },
            .{ "Gemma 3, wide heads, all weights", .{ .shape = gemma, .after = true } },
            .{ "windows on long lines", .{ .shape = gemma_long, .after = true, .full = false, .adapter = true, .most = long.n } },
            .{ "Phi-3, all weights", .{ .shape = model_test.base, .joined = true, .turn_gain = 1.19 } },
            .{ "Phi-3, DoRA, 4 bits, dropout", .{ .shape = model_test.base, .joined = true, .full = false, .adapter = true, .dora = true, .small = true, .learn = .{ .scale = 0.2, .dropout = 0.2, .key = 4 } } },
            .{ "long lines, all weights", .{ .shape = big, .most = long.n } },
            .{ "long lines, adapters, wide heads, 4 bits", .{ .shape = wide, .full = false, .adapter = true, .small = true, .most = long.n } },
        };
    };
    /// The loss and every gradient of a line, against the processor's.
    pub fn models(b: *Bench) !void {
        for (&long.tokens, &long.targets, 0..) |*t, *g, i| {
            t.* = @intCast(random.mix(1, i) % 300);
            g.* = if (i % 3 == 0) -1 else @intCast(random.mix(2, i) % 300);
        }
        for (cases) |c| {
            // Before it runs: a panic does not say which case it was.
            std.debug.print("case: {s}\n", .{c[0]});
            try b.whole(c[0], c[1]);
        }
        try b.speak();
        try b.crew();
        try b.aside();
        try b.muon();
    }
    /// Answers that are written: the processor's words, the same however much
    /// is remembered and wherever the layers wait.
    fn speak(b: *Bench) !void {
        const Own = struct {
            var made: model_test.Build(f32) = undefined;
            var engine: Engine = undefined;
        };
        var shape = model_test.base;
        shape.qk_norm = true;
        Own.made = .{};
        try Own.made.pool.start(3);
        defer Own.made.pool.stop();
        defer Own.made.memory.close();
        try Own.made.make(.{ .shape = shape, .full = false, .adapter = true, .small = true });
        const m = &Own.made.m;
        try m.remember(&Own.made.memory, 24);
        const states = try b.memory.take(optimizer.State, m.params.len);
        for (states, m.params) |*s, *p| s.* = try .init(.full, b.memory, p.w.len);
        var first: ?[42]u32 = null;
        for ([_]usize{ 1, 3, 1 }, [_]usize{ 0, 0, 3 }, [_]usize{ 19, 19, 60 }) |kept, away, least| {
            try Own.engine.init(b.memory, m, .{ .most = 24, .kept = kept, .away = away, .ahead = 1, .dropout = false, .states = .full, .answers = .{ .rows = 4, .longest = 13, .least = least, .most = 60 } });
            const bytes = Own.engine.d.used;
            const mark = b.d.used;
            defer b.d.used = mark;
            try Own.engine.fill(.{ .kind = b.d.kind, .base = try b.d.take(bytes), .size = bytes }, try b.memory.take(u8, Own.engine.ramBytes()));
            try Own.engine.push(states);
            var got: [42]u32 = undefined;
            // Where two words are almost alike 16 bits may choose the other.
            try answers.check(b.memory, &Own.engine, m, &got, 1);
            if (first) |x| try std.testing.expectEqualSlices(u32, &x, &got) else first = got;
        }
        if (b.print) std.debug.print("  answers: as on the processor\n", .{});
    }
    /// Several adapters at once, two steps long, beside each alone.
    fn crew(b: *Bench) !void {
        const Own = struct {
            var made: model_test.Build(f32) = undefined;
            var engine: Engine = undefined;
            var joined: model_test.Joined = .{};
            const learn: model.Learn = .{ .scale = 0.1 };

            fn open(to: *Bench, c: model_test.Case, kept: usize) !void {
                made = .{};
                try made.pool.start(3);
                try made.make(c);
                const states = try to.memory.take(optimizer.State, made.m.params.len);
                for (states, made.m.params) |*s, *p| s.* = try .init(.full, to.memory, p.w.len);
                try engine.init(to.memory, &made.m, .{ .most = c.most, .kept = kept, .dropout = false, .states = .full });
                const bytes = engine.d.used;
                try engine.fill(.{ .kind = to.d.kind, .base = try to.d.take(bytes), .size = bytes }, &.{});
                try engine.push(states);
                try engine.join();
            }
            fn close() void {
                made.memory.close();
                made.pool.stop();
            }
            /// The gradients of both steps of the parameters from `from` on.
            fn learned(to: *Bench, line: *const model.Line, from: usize, n: usize) ![2][][]f32 {
                var out: [2][][]f32 = undefined;
                for (&out, 1..) |*o, step| {
                    try engine.forget();
                    _ = try engine.train(line, &learn);
                    o.* = try to.memory.take([]f32, made.m.params.len);
                    for (o.*, made.m.params, 0..) |*g, *p, i| {
                        g.* = try to.memory.take(f32, p.w.len);
                        try engine.gradient(i, g.*);
                    }
                    for (0..made.m.params.len) |i| try engine.update(i, &.{ .step = step, .rate = 0.01, .decay = 0, .beta1 = 0.9, .beta2 = 0.999 });
                    try engine.join();
                    o.* = o.*[from..][0..n];
                }
                return out;
            }
        };
        const mates = &model_test.mates;
        for ([_]usize{ 1, 3 }) |kept| {
            var c: model_test.Case = .{ .shape = model_test.base, .full = false, .adapter = true, .small = true, .most = model_test.Joined.most, .crew = mates };
            const start = b.d.used;
            defer b.d.used = start;
            try Own.open(b, c, kept);
            const each: usize = Own.made.crew.each;
            const text = Own.joined.join(&Own.made.crew, &model_test.mate_lines, &.{ 0, 1, 2 });
            const all = try Own.learned(b, &text, 0, mates.len * each);
            Own.close();
            c.crew = &.{};
            var same = true;
            for (mates, &model_test.mate_lines, 0..) |mate, *line, k| {
                b.d.used = start;
                c.mate = mate;
                try Own.open(b, c, kept);
                defer Own.close();
                const one = try Own.learned(b, line, 0, each);
                for (one, all) |x, y| for (x, y[k * each ..][0..each]) |want, got| {
                    same = same and std.mem.eql(u8, std.mem.sliceAsBytes(want), std.mem.sliceAsBytes(got));
                    try b.compare("an adapter among others", got, want, 1e-2);
                };
            }
            if (b.print) std.debug.print("  {d} adapters at once, two steps, {d} layers kept: {s}\n", .{ mates.len, kept, if (same) "the same bits as alone" else "as alone, but for rounding" });
        }
    }
    /// Muon's step for each matrix of a model, beside the processor's with its
    /// 32 bits. The weights begin at 0, so that only the steps count.
    fn muon(b: *Bench) !void {
        const Own = struct {
            var made: model_test.Build(f32) = undefined;
            var engine: Engine = undefined;
        };
        Own.made = .{};
        try Own.made.pool.start(3);
        defer Own.made.pool.stop();
        defer Own.made.memory.close();
        const c: model_test.Case = .{ .shape = model_test.base, .adapter = true };
        try Own.made.make(c);
        const m = &Own.made.m;
        for ([_]optimizer.Kind{ .muon, .muon8 }) |kind| {
            const states = try b.memory.take(optimizer.State, m.params.len);
            for (states, m.params) |*s, *p| {
                s.* = try .init(kind.of(p.inner()), b.memory, p.w.len);
                @memset(p.w, 0);
            }
            try Own.engine.init(b.memory, m, .{ .most = c.most, .dropout = false, .states = kind });
            const bytes = Own.engine.d.used;
            const mark = b.d.used;
            defer b.d.used = mark;
            try Own.engine.fill(.{ .kind = b.d.kind, .base = try b.d.take(bytes), .size = bytes }, &.{});
            try Own.engine.push(states);
            var room = try optimizer.Muon.init(b.memory, 64 * 64, 64);
            for (1..3) |step| for (m.params, states, 0..) |*p, *s, i| {
                const g = try b.memory.take(f32, p.w.len);
                for (g, 0..) |*x, k| x.* = @floatCast((random.unit(step * 1000 + i, k) - 0.5) * 0.01);
                try Own.engine.d.put(Own.engine.params[i].g, std.mem.sliceAsBytes(g));
                const how: optimizer.How = .{ .step = step, .rate = 0.01, .decay = 0.1, .beta1 = 0.9, .beta2 = 0.999, .seed = 4 };
                try Own.engine.update(i, &how);
                if (s.kind.turns()) s.updateMatrix(&room, b.pool, p.w, g, p.rows, p.cols, &how, i) else s.update(b.pool, p.w, g, &how, i);
            };
            var off: f64 = 0;
            var turned: usize = 0;
            for (m.params, states, 0..) |*p, *s, i| {
                const got = try b.memory.take(f32, p.w.len);
                try Own.engine.d.get(std.mem.sliceAsBytes(got), Own.engine.params[i].w);
                if (!s.kind.turns()) {
                    try b.compare("a vector beside Muon", got, p.w, 1e-2);
                    continue;
                }
                turned += 1;
                var apart: f64 = 0;
                var length: f64 = 0;
                for (got, p.w) |x, y| {
                    apart += (@as(f64, x) - y) * (@as(f64, x) - y);
                    length += @as(f64, y) * y;
                }
                off = @max(off, @sqrt(apart / length));
            }
            if (b.print or off > 0.1) std.debug.print("  {t}: {d} matrices, off by {e:.1} of their steps at most\n", .{ kind, turned, off });
            if (off > 0.1 or turned == 0) return error.OtherResult;
        }
    }
    /// Where the optimizer's memories wait changes no bit.
    fn aside(b: *Bench) !void {
        const Own = struct {
            var made: model_test.Build(f32) = undefined;
            var engine: Engine = undefined;
        };
        Own.made = .{};
        try Own.made.pool.start(3);
        defer Own.made.pool.stop();
        defer Own.made.memory.close();
        const c: model_test.Case = .{ .shape = model_test.base, .full = false, .adapter = true, .small = true };
        try Own.made.make(c);
        const m = &Own.made.m;
        const first = try b.memory.take([]f32, m.params.len);
        for (first, m.params) |*o, *p| {
            o.* = try b.memory.take(f32, p.w.len);
            @memcpy(o.*, p.w);
        }
        for (std.enums.values(optimizer.Kind)) |kind| {
            var sums: [2]u64 = undefined;
            for ([_]bool{ false, true }, &sums) |away, *sum| {
                for (first, m.params) |x, *p| @memcpy(p.w, x);
                const states = try b.memory.take(optimizer.State, m.params.len);
                for (states, m.params) |*s, *p| s.* = try .init(kind.of(p.inner()), b.memory, p.w.len);
                try Own.engine.init(b.memory, m, .{ .most = c.most, .dropout = false, .states = kind });
                if (away) try Own.engine.putStatesAway();
                const bytes = Own.engine.d.used;
                const mark = b.d.used;
                defer b.d.used = mark;
                try Own.engine.fill(.{ .kind = b.d.kind, .base = try b.d.take(bytes), .size = bytes }, try b.memory.take(u8, Own.engine.ramBytes()));
                try Own.engine.push(states);
                _ = try Own.engine.train(&model_test.line, &c.learn);
                for (1..4) |step| for (0..m.params.len) |i| try Own.engine.update(i, &.{ .step = step, .rate = 0.01, .decay = 0.1, .beta1 = 0.9, .beta2 = 0.99, .seed = 3 });
                try Own.engine.pull(states);
                var h = std.hash.Wyhash.init(0);
                for (m.params, states) |*p, *s| {
                    h.update(std.mem.sliceAsBytes(p.w));
                    h.update(s.room);
                }
                sum.* = h.final();
            }
            if (sums[0] != sums[1]) return error.OtherResult;
        }
        for (first, m.params) |x, *p| if (std.mem.eql(f32, x, p.w)) return error.NothingLearned;
        if (b.print) std.debug.print("  the optimizer's memories in RAM: the same bits\n", .{});
    }
    /// The gradients on the card against those that lie in `params`. `again`
    /// runs the same pass on the processor; the weights are rounded after it.
    pub fn gradients(b: *Bench, name: []const u8, params: []model.Param(f32), engine: anytype, again: anytype) !void {
        // How far 16 bits lead away is not the same for all models, nor for
        // all matrices of one: as a measure, the processor's own gradients
        // with its weights rounded in two ways.
        const before = try b.memory.take([]f32, params.len);
        for (before, params) |*o, *p| {
            o.* = try b.memory.take(f32, p.g.len);
            @memcpy(o.*, p.g);
            @memset(p.g, 0);
        }
        const exact = try b.memory.take([]f32, params.len);
        for (exact, params) |*o, *p| {
            o.* = try b.memory.take(f32, p.w.len);
            @memcpy(o.*, p.w);
        }
        const rounding = try b.memory.take(f64, params.len);
        @memset(rounding, 0);
        for ([_]u32{ 0, 0x5bd1e995 }) |way| {
            for (params, exact) |*p, from| {
                @memset(p.g, 0);
                for (p.w, from, 0..) |*w, x, i| w.* = kernels.fromBrain(kernels.spread(x, @as(u32, @intCast(i)) +% way));
            }
            try again.run();
            for (rounding, params, before) |*sum, *p, right| {
                for (p.g, right) |x, y| sum.* += (@as(f64, x) - y) * (@as(f64, x) - y) / 2;
            }
        }
        var length: f64 = 0;
        var off: f64 = 0;
        var moved: f64 = 0;
        var seen: f64 = 0;
        for (params, before, rounding, 0..) |*p, right, rounded, i| {
            const g = try b.memory.take(f32, p.g.len);
            try engine.gradient(i, g);
            // `square` adds up the whole of the place, so nothing may lie
            // behind a gradient.
            var room: [256]u8 = undefined;
            const bytes = g.len * 4;
            const behind = room[0 .. std.mem.alignForward(usize, bytes, 256) - bytes];
            if (behind.len > 0) try engine.d.get(behind, engine.params[i].g + bytes);
            if (!std.mem.allEqual(u8, behind, 0)) {
                std.debug.print("  {s}: something was written behind the gradient of {s} {d} ({d} by {d}): WRONG\n", .{ name, p.name, i, p.rows, p.cols });
                b.failed = true;
            }
            for (g) |x| seen += @as(f64, x) * x;
            var own_off: f64 = 0;
            var own: f64 = 0;
            for (g, right) |x, y| {
                own_off += (@as(f64, x) - y) * (@as(f64, x) - y);
                own += @as(f64, y) * y;
            }
            off += own_off;
            length += own;
            moved += rounded;
            // Nothing to learn, here and there: as it should be.
            if (own == 0 and own_off == 0) continue;
            const is = @sqrt(own_off / own);
            const may = @sqrt(rounded / own);
            if (is < 0.06) continue;
            const bad = !(is < 0.008 + 2 * may);
            if (bad or b.print) std.debug.print("  {s}: the gradient of {s} {d} is off by {e:.1}; rounding the weights alone makes {e:.1}{s}\n", .{ name, p.name, i, is, may, if (bad) ": WRONG" else "" });
            if (bad) b.failed = true;
        }
        length = @sqrt(length);
        // The card's sum against the gradients that came from it; how far
        // those are from the processor's is judged below.
        const whole_length = @sqrt(try engine.square());
        const sums = @abs(whole_length - @sqrt(seen)) <= 1e-6 * @sqrt(seen);
        if (!sums) {
            std.debug.print("  {s}: the gradients are {d:.5} long together, the card's sum says {d:.5}: WRONG\n", .{ name, @sqrt(seen), whole_length });
            b.failed = true;
        }
        // One matrix alone, before and after its numbers have a limit.
        for (params, 0..) |*p, i| {
            const g = try b.memory.take(f32, p.g.len);
            try engine.gradient(i, g);
            var top: f32 = 0;
            var before_it: f64 = 0;
            for (g) |x| {
                top = @max(top, @abs(x));
                before_it += @as(f64, x) * x;
            }
            const same = @abs(try engine.squareOne(i) - before_it) <= 1e-6 * before_it;
            try engine.clampGradient(i, top / 2);
            var after_it: f64 = 0;
            for (g) |x| {
                const y = @max(-top / 2, @min(top / 2, x));
                after_it += @as(f64, y) * y;
            }
            if (same and @abs(try engine.squareOne(i) - after_it) <= 1e-6 * after_it) continue;
            std.debug.print("  {s}: the gradient of {s} {d} has another length after its numbers were limited: WRONG\n", .{ name, p.name, i });
            b.failed = true;
        }
        const good = @sqrt(off) / length < 0.008 + 2 * @sqrt(moved) / length;
        if (b.print or !good or @sqrt(moved) > 0.05 * length) std.debug.print("  {s}: {d} gradients, {d:.5} long here and {d:.5} on the card, off by {e:.1} of that; rounding the weights alone makes {e:.1}{s}\n", .{ name, params.len, length, whole_length, @sqrt(off) / length, @sqrt(moved) / length, if (good) "" else ": WRONG" });
        if (!good) b.failed = true;
    }
    fn whole(b: *Bench, name: []const u8, what: model_test.Case) !void {
        var c = what;
        if (c.judged) c.learn.judge = model_test.judge;
        const Own = struct {
            var made: model_test.Build(f32) = undefined;
            var engine: Engine = undefined;
        };
        Own.made = .{};
        try Own.made.pool.start(3);
        defer Own.made.pool.stop();
        defer Own.made.memory.close();
        try Own.made.make(c);
        const m = &Own.made.m;
        const line = if (c.most == long.n) &long.line else if (c.beside) &model_test.beside_line else if (c.given) &model_test.given_line else if (c.eyes != null) &model_test.seen_line else &model_test.line;
        if (c.follow > 0) c.learn.follow = .{ .share = c.follow, .vectors = try Own.made.others(line.tokens.len) };
        // Where a rounded number lies between two levels 16 bits may choose
        // the other. So that this comes from the adapters alone, the frozen
        // matrices are numbers of 16 bits to begin with.
        const limit: f64 = if (c.practise != null) 2e-2 else 3e-3;
        if (c.practise != null) for (m.layers) |*l| {
            var all = l.all();
            while (all.next()) |x| if (x.weight == .plain and x.out > 0) {
                const w = try b.memory.take(f32, x.out * x.in);
                m.with = .none;
                m.merged(x, w);
                m.with = .own;
                for (w) |*v| v.* = kernels.fromBrain(kernels.toBrain(v.*));
                x.weight = .{ .plain = .of(w.ptr, x.in) };
            };
        };
        m.renew();
        try Own.engine.init(b.memory, m, .{ .most = c.most, .kept = if (c.recompute == .off) m.shape.layers else @min(c.kept, m.shape.layers), .away = c.away, .inputs_away = c.inputs_away, .keep_start = c.dora, .ahead = 1, .dropout = c.learn.dropout > 0, .vectors = c.vectors, .practise = c.practise, .follows = c.follow > 0, .states = .full });
        const bytes = Own.engine.d.used;
        const mark = b.d.used;
        defer b.d.used = mark;
        try Own.engine.fill(.{ .kind = b.d.kind, .base = try b.d.take(bytes), .size = bytes }, try b.memory.take(u8, Own.engine.ramBytes()));
        const states = try b.memory.take(optimizer.State, m.params.len);
        for (states, m.params) |*s, *p| s.* = try .init(.full, b.memory, p.w.len);
        try Own.engine.push(states);
        try Own.engine.renew();
        if (c.dora) {
            // Passes without the adapter, and with it as it began.
            try m.keepStart(b.memory);
            try Own.engine.keepStart();
            // Which matrices a layer has hangs on its kind.
            const with_b = for (&m.layers[0].linear) |*x| {
                if (x.b != model.no_param) break x.b;
            } else return error.NoAdapter;
            const p = &m.params[with_b];
            for (p.w) |*x| x.* += 0.3;
            try Own.engine.push(states);
            m.renew();
            try Own.engine.renew();
            var seen: [3]f64 = undefined;
            for (std.enums.values(model.With), &seen) |with, *o| {
                m.with = with;
                Own.engine.with = with;
                o.* = try m.loss(line);
                try b.compare("  loss of another adapter", &.{@floatCast(try Own.engine.loss(line))}, &.{@floatCast(o.*)}, limit);
            }
            m.with = .own;
            Own.engine.with = .own;
            if (seen[0] == seen[1] or seen[0] == seen[2] or seen[1] == seen[2]) return error.SameLoss;
        }

        // Of vectors: how far they lie along some other vectors near them.
        const Both = struct {
            pulls: ?[]f32 = null,
            room: []f32,
            by: ?model.Reader(f32) = null,
            fn weigh(raw: *anyopaque, n: usize) void {
                const o: *@This() = @ptrCast(@alignCast(raw));
                const width = o.pulls.?.len / n;
                @memcpy(o.by.?.pulls[0 .. n * width], o.pulls.?);
            }
            fn loss(o: *const @This(), x: anytype, at: *const model.Line) !f64 {
                const p = o.pulls orelse return x.loss(at);
                try x.vectors(at, null, o.room);
                return M.sumProduct(o.room[0..p.len], p);
            }
            fn train(o: *const @This(), x: anytype, at: *const model.Line, how: *const model.Learn) !f64 {
                const p = o.pulls orelse return x.train(at, how);
                if (o.by) |*by| {
                    try x.trainRead(at, how, by);
                    return M.sumProduct(o.room[0..p.len], p);
                }
                try x.vectors(at, how, o.room);
                try x.trainVectors(at, how, p);
                return M.sumProduct(o.room[0..p.len], p);
            }
        };
        var both: Both = .{ .room = try b.memory.take(f32, c.most * m.shape.width) };
        if (c.vectors) {
            var marked: usize = 0;
            for (line.targets) |t| marked += @intFromBool(t >= 0);
            const pulls = try b.memory.take(f32, marked * m.shape.width);
            try m.vectors(line, null, pulls);
            for (pulls, 0..) |*x, i| x.* *= @floatCast(0.2 + random.unit(8, i));
            both.pulls = pulls;
            if (c.read) both.by = .{ .context = &both, .vectors = both.room, .pulls = try b.memory.take(f32, pulls.len), .weigh = Both.weigh };
        }
        const want = try both.loss(m, line);
        const plain = try both.loss(&Own.engine, line);
        const taught = try both.train(m, line, &c.learn);
        // The gradients of the eyes come from the host, from the same places.
        const right = try b.memory.take([]f32, if (c.eyes != null) m.params.len else 0);
        for (right, m.params[0..right.len]) |*o, *p| {
            o.* = try b.memory.take(f32, p.g.len);
            @memcpy(o.*, p.g);
            @memset(p.g, 0);
        }
        const got = try both.train(&Own.engine, line, &c.learn);
        if (right.len > 0) _ = try Own.engine.square();
        for (right, m.params[0..right.len]) |from, *p| @memcpy(p.g, from);
        if (b.print) std.debug.print("  {s}: loss {d:.5} here, {d:.5} on the card\n", .{ name, want, plain });
        try b.compare("  loss", &.{@floatCast(plain)}, &.{@floatCast(want)}, limit);
        try b.compare("  loss while learning", &.{@floatCast(got)}, &.{@floatCast(taught)}, limit);
        const first = try b.memory.take(f32, m.params[0].w.len);
        @memcpy(first, m.params[0].w);
        const Again = struct {
            both: *const Both,
            m: *model.Model(f32),
            line: *const model.Line,
            learn: *const model.Learn,
            pub fn run(o: *const @This()) !void {
                _ = try o.both.train(o.m, o.line, o.learn);
            }
        };
        try b.gradients(name, m.params, &Own.engine, &Again{ .both = &both, .m = m, .line = line, .learn = &c.learn });
        // There and back: the first step moves each number by the rate.
        try Own.engine.update(0, &.{ .step = 1, .rate = 0.01, .decay = 0, .beta1 = 0.9, .beta2 = 0.999 });
        try Own.engine.pull(states);
        var most: f64 = 0;
        for (first, m.params[0].w) |x, y| most = @max(most, @abs(x - y));
        if (most < 0.0099 or most > 0.0101) b.failed = true;
    }
};

const S = struct {
    var pool: Pool = .{};
    var memory: Memory = .{};
};
pub fn played(comptime what: fn (*Bench) anyerror!void) !void {
    try S.pool.start(3);
    defer S.pool.stop();
    defer S.memory.close();
    play.open();
    defer play.close();
    const room = try S.memory.take(u8, 64 << 20);
    var b: Bench = .{ .d = .{ .kind = .{ .played = &S.pool }, .base = @intFromPtr(room.ptr), .size = room.len }, .memory = &S.memory, .pool = &S.pool };
    try what(&b);
    try std.testing.expect(!b.failed);
}
test "card: every operator, there and back, against the processor's" {
    try played(Bench.operators);
}
test "card: loss and gradients of whole models" {
    try played(Bench.models);
}
test "card: the PTX was made from this source" {
    // The first line of the PTX holds the check sum that stands here.
    var hash = std.hash.Wyhash.init(0);
    for ([_][]const u8{ @embedFile("card_kernels.sig"), @embedFile("card_teams.sig"), @embedFile("codes.sig"), @embedFile("random.sig") }) |source| {
        // The same with either kind of line ends.
        var parts = std.mem.splitScalar(u8, source, '\r');
        while (parts.next()) |part| hash.update(part);
    }
    var line: [40]u8 = undefined;
    const want = try std.fmt.bufPrint(&line, "// source {x:0>16}", .{hash.final()});
    if (std.mem.startsWith(u8, card.ptx, want)) return;
    std.debug.print("make card_kernels.ptx again; its first line is then: {s}\n", .{want});
    return error.OldKernels;
}
