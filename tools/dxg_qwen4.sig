//! Native direct-SM120 text generation for the local split Qwen4 model.
const std = @import("std");
const linux = std.os.linux;
const dxg = @import("dxg");
const gpu = @import("gpu");
const nvidia = @import("nvidia");
const gguf = @import("gguf");
const mapped_gguf = @import("gguf_linux_source");
const Mapping = mapped_gguf.Mapping;
const qwen = @import("qwen4_plan");
const native = @import("qwen4_gpu");
const quant = @import("quantized_linear");
const cpu = @import("qwen4_cpu_experts");
const lanes = @import("lane_pool");
const tokenizer = @import("tokenizer");
const ti = @import("tokenizer_index");
const protocol = @import("engine_protocol");
const chat = @import("chat_encode");
const engine_serve = @import("engine_serve");
const engine_stdio = @import("engine_stdio");

const capacity = 2048;
const max_context = 131072;
var index: gguf.Index(capacity) = undefined;
var scratch: gguf.Index(capacity) = undefined;
var plan: qwen.Plan = undefined;
var adapter: gpu.nvidia_device.Adapter = .{};
var executor: native.Executor(capacity, max_context) = undefined;
var work: native.Work = undefined;
var cpu_pool: lanes.LanePool(16) = .{};
var cpu_runner: cpu.Runner = undefined;
var vocab: ti.VocabularyIndex(262144, 524288) = undefined;
var merges: ti.MergeIndex(524288, 512) = undefined;
var tokens: [max_context]u32 = undefined;
var generated_ids: [max_context]u32 = undefined;
var audit_ids: [max_context]u32 = undefined;
var lookup_draft: LookupDraft = .{};
/// Standard error under --serve: standard output is the protocol's then.
var log_fd: i32 = 1;

fn out(comptime fmt: []const u8, args: anytype) void {
    var buffer: [768]u8 = undefined;
    const message = std.fmt.bufPrint(&buffer, fmt, args) catch return;
    _ = linux.write(log_fd, message.ptr, message.len);
}

fn writable(bytes: usize) ![]align(4096) u8 {
    const address: isize = @bitCast(linux.mmap(null, bytes, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED, .ANONYMOUS = true }, -1, 0));
    if (address < 0) return error.MapFailed;
    const base: [*]align(4096) u8 = @ptrFromInt(@as(usize, @intCast(address)));
    return base[0..bytes];
}

fn nowNs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

fn wallNs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

fn cpuNs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.PROCESS_CPUTIME_ID, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

const Input = struct {
    line: [1 << 20]u8 = undefined,
    chunk: [8192]u8 = undefined,
    cursor: usize = 0,
    limit: usize = 0,
    fn next(self: *Input) !?[]const u8 {
        var n: usize = 0;
        while (true) {
            if (self.cursor == self.limit) {
                const count: isize = @bitCast(linux.read(0, &self.chunk, self.chunk.len));
                if (count == -@as(isize, @intFromEnum(linux.E.INTR))) continue;
                if (count < 0) return error.ReadFailed;
                if (count == 0) {
                    if (n == 0) return null;
                    break;
                }
                self.cursor = 0;
                self.limit = @intCast(count);
            }
            const remaining = self.chunk[self.cursor..self.limit];
            const newline = std.mem.indexOfScalar(u8, remaining, '\n');
            const bytes = newline orelse remaining.len;
            if (bytes > self.line.len - n) return error.PromptCapacity;
            @memcpy(self.line[n..][0..bytes], remaining[0..bytes]);
            n += bytes;
            self.cursor += bytes;
            if (newline != null) {
                self.cursor += 1;
                break;
            }
        }
        return self.line[0..if (n != 0 and self.line[n - 1] == '\r') n - 1 else n];
    }
};

/// Reuse a pair of tokens only when two earlier occurrences have the same
/// continuation. This proposes tokens; the full target verifies both.
const LookupDraft = struct {
    const suffix = 3;
    const lookup_slots = 1 << 16;
    positions: [lookup_slots][2]u32 = @splat(.{0, 0}),
    indexed: usize = 0,

    fn reset(self: *LookupDraft) void {
        @memset(&self.positions, .{0, 0});
        self.indexed = 0;
    }

    fn slot(prefix: *const [suffix]u32) usize {
        return @intCast(std.hash.Wyhash.hash(0, std.mem.asBytes(prefix)) % lookup_slots);
    }

    fn propose(self: *LookupDraft, history: []const u32) ?[2]u32 {
        if (history.len < suffix + 2) return null;
        while (self.indexed + suffix + 2 <= history.len) : (self.indexed += 1) {
            const hash_slot = slot(history[self.indexed..][0..suffix]);
            const pair = &self.positions[hash_slot];
            pair[1] = pair[0];
            pair[0] = @intCast(self.indexed + 1);
        }
        const prefix = history[history.len - suffix ..][0..suffix];
        const pair = self.positions[slot(prefix)];
        if (pair[1] == 0) return null;
        var candidates: [2][2]u32 = undefined;
        for (pair, &candidates) |position, *candidate| {
            const start = position - 1;
            if (!std.mem.eql(u32, prefix, history[start..][0..suffix])) return null;
            candidate.* = history[start + suffix ..][0..2].*;
        }
        return if (std.mem.eql(u32, &candidates[0], &candidates[1])) candidates[0] else null;
    }
};

fn topLogits(logits: []const f32) void {
    var best: [8]u32 = undefined;
    for (&best, 0..) |*id, rank| {
        var index_best: ?usize = null;
        for (logits, 0..) |score, i| {
            for (best[0..rank]) |previous| { if (previous == i) break; } else {
                if (index_best == null or score > logits[index_best.?]) index_best = i;
            }
        }
        id.* = @intCast(index_best.?);
        out("top {d} {d} {d:.6}\n", .{ rank, id.*, logits[id.*] });
    }
}

/// --serve: the engine behind engine_serve, over the same executor calls and
/// in the same order as the interactive mode.
const ServeBackend = struct {
    bulk: bool,
    chain: bool,
    drafts: bool,
    speculate: bool,
    lookup: bool,
    depth: DraftDepth,
    end_token: ?u32,
    controller: DepthController = .{},

    /// How many states may be saved.
    room: usize = 0,

    pub fn reset(_: *ServeBackend) !void {
        try executor.reset();
    }

    /// Reading goes on at full speed from the edge of an index pool.
    pub const mark_step = index_pool;
    const Saved = struct { bytes: []align(4096) u8 = &.{}, place: @TypeOf(executor).Place = .{} };
    var saved: [256]Saved = @splat(.{});

    pub fn marks(self: *const ServeBackend) usize {
        return self.room;
    }
    pub fn markBytes(_: *const ServeBackend) usize {
        return executor.stateBytes();
    }
    pub fn mark(_: *ServeBackend, slot: usize) !bool {
        const to = &saved[slot];
        if (to.bytes.len == 0) to.bytes = writable(executor.stateBytes()) catch return false;
        to.place = try executor.saveState(to.bytes);
        return true;
    }
    pub fn goBack(_: *ServeBackend, slot: usize) !void {
        try executor.restoreState(saved[slot].bytes, saved[slot].place);
    }

    // ── What happens inside the model, for whoever watches ──

    const Look = native.Look;
    const looks = struct {
        const streams = qwen.streams;
        const cells = Look.cells / streams;
        var columns: [Look.columns]u8 = undefined;
        const layout: protocol.Layout = .{
            .ops = "lookup,mix_in,remember,mix_again,pick,fetch,experts,word",
            .experts = qwen.experts,
            .active = qwen.active_experts,
            .streams = streams,
            .looks = most_back,
            .parts = parts,
        };
        /// Of each layer that looks back.
        const most_back = 8;
        const parts = 32;
        var back: [Look.max_backs * most_back]engine_serve.Looked.Earlier = undefined;
        var text: [16 << 10]u8 = undefined;
        var guesses: [4]engine_serve.Looked.Guess = undefined;
    };
    const Pass = struct { tokens: [3]u32 = @splat(0), rows: u32 = 0, read: u32 = 0, kept: u32 = 0, layer: ?u32 = null, collect_ns: u64 = 0 };
    var pass: Pass = .{};

    pub fn describe(_: *const ServeBackend, ready: *protocol.Ready) void {
        for (looks.columns[0..qwen.trunk_layers], executor.plan.layers[0..qwen.trunk_layers]) |*c, *layer| c.* = if (layer.recurrent) 'r' else 'a';
        looks.columns[Look.guessing] = 'g';
        looks.columns[Look.head] = 'h';
        var layout = looks.layout;
        layout.columns = &looks.columns;
        ready.look = layout;
    }

    pub fn look(_: *ServeBackend, wanted: ?engine_serve.Ask) void {
        pass = .{};
        const ask = wanted orelse return executor.endLook();
        executor.beginLook(ask.layer) catch return executor.endLook();
        pass.layer = executor.look.layer;
    }

    fn passed(these: []const u32, read: usize, kept: usize) void {
        pass.read = @intCast(read);
        pass.kept = @intCast(kept);
        pass.rows = @intCast(@min(these.len, pass.tokens.len));
        @memcpy(pass.tokens[0..pass.rows], these[0..pass.rows]);
        if (!executor.look.on) return;
        const start = nowNs();
        executor.readLook();
        pass.collect_ns = nowNs() - start;
    }

    pub fn looked(_: *ServeBackend, i: usize) ?engine_serve.Looked {
        const measured = &executor.look;
        if (!measured.on or pass.read == 0 or i >= @max(1, pass.rows)) return null;
        const start = nowNs();
        var times: [Look.columns * Look.op_count]u32 = undefined;
        var total = measured.other_ns;
        for (measured.ns, 0..) |column, c| for (column, 0..) |ns, op| {
            total += ns;
            times[c * Look.op_count + op] = std.math.lossyCast(u32, (ns + 500) / 1000);
        };
        var used: usize = 0;
        const out_text = &looks.text;
        var seen: protocol.Seen = .{
            .id = 0,
            .pass = 0,
            .at = @intCast(i),
            .read = if (pass.rows == 0) pass.read else 1,
            .row = @intCast(i),
            .rows = @max(1, pass.rows),
            .us = std.math.lossyCast(u32, total / 1000),
            .other_us = std.math.lossyCast(u32, measured.other_ns / 1000),
            .times = protocol.writeNumbers(out_text, &used, &times),
        };
        var found: engine_serve.Looked = .{ .seen = seen, .token = if (pass.rows == 0) null else pass.tokens[i] };
        // Of a block only the times.
        if (i < measured.rows and i < pass.rows) {
            const layers = qwen.trunk_layers;
            const active = qwen.active_experts;
            var chosen: [layers * active]u32 = undefined;
            var shares: [layers * (active + 1)]u32 = undefined;
            var fetched: [layers]u32 = undefined;
            var strength: [layers * looks.streams]f32 = undefined;
            for (0..layers) |layer| {
                const row = executor.lookRow(layer, i);
                chosen[layer * active ..][0..active].* = row.chosen;
                for (shares[layer * (active + 1) ..][0 .. active + 1], row.weights[0 .. active + 1]) |*share, w| share.* = std.math.lossyCast(u32, @round(w * 1000));
                fetched[layer] = row.fetched;
                for (strength[layer * looks.streams ..][0..looks.streams], 0..) |*x, stream| {
                    var sum: f32 = 0;
                    for (row.squares[stream * looks.cells ..][0..looks.cells]) |square| sum += square;
                    x.* = @sqrt(sum / looks.cells);
                }
            }
            if (std.mem.allEqual(bool, &measured.routed, true)) {
                seen.experts = protocol.writeNumbers(out_text, &used, &chosen);
                seen.shares = protocol.writeNumbers(out_text, &used, &shares);
                seen.fetched = protocol.writeNumbers(out_text, &used, &fetched);
            }
            seen.strength = protocol.writeNumbers(out_text, &used, &strength);
            var spread: [Look.max_backs * looks.parts]u32 = undefined;
            var backs: usize = 0;
            const whole = for (executor.plan.layers[0..layers], 0..) |*layer, n| {
                if (layer.recurrent) continue;
                const looked_back = executor.lookedBack(n, i) orelse break false;
                backTo(&looked_back, looks.back[backs * looks.most_back ..][0..looks.most_back], spread[backs * looks.parts ..][0..looks.parts]);
                backs += 1;
            } else true;
            if (whole) {
                found.back = looks.back[0 .. backs * looks.most_back];
                seen.spread = protocol.writeNumbers(out_text, &used, spread[0 .. backs * looks.parts]);
            }
            if (pass.layer) |layer| {
                seen.layer = layer;
                if (measured.scored) seen.scores = protocol.writeNumbers(out_text, &used, executor.lookScores(i));
                var values: [Look.cells]f32 = undefined;
                for (&values, executor.lookRow(layer, i).squares) |*x, square| x.* = @sqrt(square);
                seen.values = protocol.writeNumbers(out_text, &used, &values);
            }
        }
        // The head's work on a prompt is for its last word.
        const guessed: ?usize = if (measured.guessed == 0) null else if (measured.guessed == measured.rows and i < measured.guessed) i else if (measured.guessed == 1 and i + 1 == @max(1, pass.rows)) 0 else null;
        if (guessed) |row| {
            likeliest(executor.lookNext(row), &looks.guesses);
            found.next = &looks.guesses;
        }
        seen.cost_us = std.math.lossyCast(u32, (measured.watching_ns + pass.collect_ns + nowNs() - start) / 1000);
        found.seen = seen;
        return found;
    }

    /// The words that count most, and the shares of equal parts of the text.
    fn backTo(all: *const Look.Back, best: []engine_serve.Looked.Earlier, spread: []u32) void {
        var sums: [looks.parts]f32 = @splat(0);
        for (best) |*one| one.* = .{ .at = 0, .share = 0 };
        for (all.shares, 0..) |share, row| {
            const at = all.place(row);
            sums[protocol.partOf(at, all.visible, sums.len)] += share;
            if (share <= best[best.len - 1].share) continue;
            var to = best.len - 1;
            while (to > 0 and best[to - 1].share < share) : (to -= 1) best[to] = best[to - 1];
            best[to] = .{ .at = at, .share = share };
        }
        for (spread, sums) |*out_share, sum| out_share.* = std.math.lossyCast(u32, @round(sum * 1000));
    }

    /// The likeliest words and their shares of all.
    fn likeliest(scores: []const f32, best: []engine_serve.Looked.Guess) void {
        for (best) |*one| one.* = .{ .token = 0, .share = -std.math.inf(f32) };
        for (scores, 0..) |score, id| {
            if (!(score > best[best.len - 1].share)) continue;
            var at = best.len - 1;
            while (at > 0 and score > best[at - 1].share) : (at -= 1) best[at] = best[at - 1];
            best[at] = .{ .token = @intCast(id), .share = score };
        }
        const top = best[0].share;
        var sum: f32 = 0;
        // What lies further below adds less than a thousandth in all.
        for (scores) |score| if (score > top - 20) {
            sum += @exp(score - top);
        };
        for (best) |*one| one.share = @exp(one.share - top) / sum;
    }

    pub fn prefill(self: *ServeBackend, rest: []const u32, _: engine_serve.Control) !engine_serve.Chunk {
        // A turn may continue at any position. Whole index pools, and the
        // padded last chunk, need it on a pool's edge.
        const ragged = executor.position % index_pool;
        const step = if (ragged == 0) 0 else index_pool - ragged;
        const read: usize, const token = if (self.bulk and step != 0 and rest.len >= step + native.bulk_prefill_tokens)
            try self.prefillFew(rest[0..step], false)
        else if (if (self.bulk) executor.nextSpan(rest.len) else null) |span|
            .{ span.tokens, try executor.prefillPadded(rest[0..span.tokens], span.rows, span.tokens == rest.len) }
        else
            try self.prefillFew(rest, true);
        passed(if (read <= 3) rest[0..read] else &.{}, read, read);
        if (read == rest.len) {
            if (self.lookup) lookup_draft.reset();
            self.controller = .{};
        }
        return .{ .read = read, .token = token };
    }

    /// At most three tokens; `last`: the prompt ends with `rest`.
    fn prefillFew(self: *ServeBackend, rest: []const u32, last: bool) !struct { usize, u32 } {
        if (self.chain and rest.len >= 3) return .{ 3, try executor.prefillTriplet(rest[0..3].*, last and rest.len == 3) };
        if (executor.pair_enabled and rest.len >= 2) return .{ 2, try executor.prefillPair(rest[0], rest[1], last and rest.len == 2) };
        if (self.drafts) _ = try executor.draft(rest[0], false);
        return .{ 1, try executor.step(rest[0], last and rest.len == 1) };
    }

    pub fn advance(self: *ServeBackend, history: []const u32, left: usize, greedy: bool) !engine_serve.Step {
        const token = history[history.len - 1];
        if (executor.position + 1 != history.len) return error.WrongPosition;
        if (!greedy or !self.speculate or left == 1) {
            // The draft's own cache must hold every token of a state that a
            // later turn may continue.
            if (self.drafts) _ = try executor.draft(token, false);
            const next = try executor.step(token, true);
            passed(&.{token}, 1, 1);
            return .{ .next = next };
        }
        var cached = if (self.chain and self.lookup) lookup_draft.propose(history) else null;
        // Nothing past the end of an answer may enter the state.
        if (cached) |ids| if (self.isEnd(ids[0])) {
            cached = null;
        };
        const adapt = self.chain and self.depth == .adaptive and cached == null;
        const double = self.chain and (cached != null or self.depth == .double or (adapt and self.controller.choose()));
        const start = if (adapt) nowNs() else 0;
        var proposed: [2]u32 = undefined;
        if (cached) |ids| proposed = ids else proposed[0] = try executor.draft(token, true);
        var step: engine_serve.Step = .{ .next = 0 };
        if (double and !self.isEnd(proposed[0])) {
            if (cached == null) proposed[1] = try executor.draftNext(proposed[0]);
            const verified = if (cached == null) try executor.verifyTriplet(token, proposed) else try executor.verifyLookupTriplet(token, proposed);
            step = .{ .accepted = proposed, .count = verified.accepted, .next = verified.token };
            passed(&.{ token, proposed[0], proposed[1] }, 3, 1 + step.count);
        } else {
            const verified = try executor.verifyPair(token, proposed[0]);
            step = .{ .accepted = proposed, .count = @intFromBool(verified.accepted), .next = verified.token };
            passed(&.{ token, proposed[0] }, 2, 1 + step.count);
        }
        if (adapt) self.controller.observe(double, nowNs() - start, 1 + step.count);
        return step;
    }

    pub fn logits(_: *ServeBackend) ![]const f32 {
        return executor.readLogits();
    }

    fn isEnd(self: *const ServeBackend, token: u32) bool {
        return self.end_token != null and self.end_token.? == token;
    }
    const index_pool = 4;
};

const ServeCodec = chat.QwenCodec(@TypeOf(vocab), @TypeOf(merges));
var serve_server: engine_serve.Server(ServeBackend, ServeCodec, engine_stdio.Host, max_context, qwen.vocabulary) = undefined;
var serve_host: engine_stdio.Host = .{ .in = 0, .out = 1 };
var serve_ready = false;
var template_text: [64 << 10]u8 = undefined;

fn serveEvent(event: protocol.Event) !void {
    var line: [4096]u8 = undefined;
    try serve_host.write(try protocol.writeEvent(&line, event));
}

/// The model's storage while it loads under --serve: tells how far that is by
/// the layer being read, since not every expert is.
const LoadingSource = struct {
    inner: gguf.Source,
    loading: bool = true,
    told_ns: u64 = 0,
    fraction: f32 = 0,
    /// Whether progress goes out as events.
    telling: bool,
    pool: lanes.LanePool(7) = .{},

    /// A Windows-backed mount answers one request at a time per reader, so
    /// eight readers get about four times the bytes a second of one.
    const Part = struct {
        inner: gguf.Source,
        offset: u64,
        bytes: []u8,
        failed: std.atomic.Value(bool) = .init(false),

        fn run(raw: *anyopaque, lane: usize, count: usize) void {
            const part: *Part = @ptrCast(@alignCast(raw));
            const start = part.bytes.len * lane / count;
            const end = part.bytes.len * (lane + 1) / count;
            if (!part.inner.read_at(part.inner.context, part.offset + start, part.bytes[start..end])) part.failed.store(true, .release);
        }
    };
    /// Fault a mapped tensor in from several threads before it is copied.
    const Touch = struct {
        bytes: []const u8,

        fn run(raw: *anyopaque, lane: usize, count: usize) void {
            const touch: *Touch = @ptrCast(@alignCast(raw));
            const block = 1 << 20;
            const blocks = (touch.bytes.len + block - 1) / block;
            var i = lane;
            while (i < blocks) : (i += count) {
                var at = i * block;
                const end = @min(touch.bytes.len, at + block);
                while (at < end) : (at += 4096) std.mem.doNotOptimizeAway(@as(*const volatile u8, &touch.bytes[at]).*);
            }
        }
    };
    const parallel_from = 512 << 10;

    fn finish(self: *LoadingSource) void {
        self.loading = false;
        self.pool.stop();
    }

    fn source(self: *LoadingSource) gguf.Source {
        return .{ .context = self, .size = self.inner.size, .read_at = readAt, .map_at = if (self.inner.map_at != null) mapAt else null };
    }
    fn from(context: *const anyopaque) *LoadingSource {
        return @ptrCast(@alignCast(@constCast(context)));
    }
    fn readAt(context: *const anyopaque, offset: u64, bytes: []u8) bool {
        const self = from(context);
        if (self.loading) self.tell(offset);
        if (self.loading and self.pool.count != 0 and bytes.len >= parallel_from) {
            var part: Part = .{ .inner = self.inner, .offset = offset, .bytes = bytes };
            _ = self.pool.run(self.pool.count, &Part.run, &part);
            return !part.failed.load(.acquire);
        }
        return self.inner.read_at(self.inner.context, offset, bytes);
    }
    fn mapAt(context: *const anyopaque, offset: u64, length: usize, alignment: usize) ?[*]const u8 {
        const self = from(context);
        if (self.loading) self.tell(offset);
        const bytes = self.inner.map_at.?(self.inner.context, offset, length, alignment) orelse return null;
        if (self.loading and self.pool.count != 0 and length >= parallel_from and length <= 1 << 30) {
            var touch: Touch = .{ .bytes = bytes[0..length] };
            _ = self.pool.run(self.pool.count, &Touch.run, &touch);
        }
        return bytes;
    }
    fn tell(self: *LoadingSource, offset: u64) void {
        if (!self.telling) return;
        const now = nowNs();
        if (now - self.told_ns < 100 * std.time.ns_per_ms) return;
        self.told_ns = now;
        for (index.tensors[0..index.tensor_count]) |*tensor| {
            if (offset < tensor.file_offset or offset - tensor.file_offset >= tensor.byte_size) continue;
            const name = std.mem.sliceTo(&tensor.name, 0);
            if (!std.mem.startsWith(u8, name, "blk.")) return;
            const end = std.mem.indexOfScalarPos(u8, name, 4, '.') orelse return;
            const layer = std.fmt.parseInt(u32, name[4..end], 10) catch return;
            const fraction = @min(0.99, @as(f32, @floatFromInt(layer + 1)) / (qwen.trunk_layers + 1));
            if (fraction <= self.fraction) return;
            self.fraction = fraction;
            return serveEvent(.{ .loading = fraction }) catch {};
        }
    }
};

/// The first shard's file name without what every shard's has.
fn modelName(path: []const u8) []const u8 {
    var name = path[if (std.mem.lastIndexOfScalar(u8, path, '/')) |at| at + 1 else 0..];
    if (std.mem.endsWith(u8, name, ".gguf")) name = name[0 .. name.len - 5];
    const shard = "-00001-of-00002";
    return if (std.mem.endsWith(u8, name, shard)) name[0 .. name.len - shard.len] else name;
}

const Mode = enum { demand, resident, adaptive, @"draft-probe", mtp, audit, @"audit-demand", @"mtp-shortlist", @"audit-shortlist", @"mtp-chain", @"audit-chain", @"mtp-chain-lazy", @"audit-chain-lazy", @"mtp-chain-hybrid", @"audit-chain-hybrid" };

const DraftDepth = enum { single, double, adaptive };

/// Measure actual elapsed cost per emitted token. Sample both verification
/// widths periodically so an input whose acceptance rate changes can adapt.
const DepthController = struct {
    steps: u32 = 0,
    elapsed: [2]u64 = @splat(0),
    emitted: [2]u64 = @splat(0),

    fn choose(self: *DepthController) bool {
        const phase = self.steps % 32;
        if (phase == 0) {
            self.elapsed = @splat(0);
            self.emitted = @splat(0);
        }
        if (phase < 4) return false;
        if (phase < 8) return true;
        return self.elapsed[1] * self.emitted[0] <= self.elapsed[0] * self.emitted[1];
    }

    fn observe(self: *DepthController, double: bool, elapsed: u64, emitted: usize) void {
        const slot: usize = @intFromBool(double);
        self.elapsed[slot] += elapsed;
        self.emitted[slot] += emitted;
        self.steps += 1;
    }
};

const PromptSchedule = struct { bulk: u32, experts: u32, mirror: bool = false, tensor: bool = false, tensor_prefill_only: bool = false, attention: bool = false, prefetch: bool = false, bulk_ple: bool = false, persistent_union: bool = false, depth: DraftDepth = .double, bulk_draft: bool = false, bulk_index: bool = false, fused_hc: bool = false, stage_experts: bool = false, prompt_panels: bool = false, prompt_tensor: bool = false, tensor_parts: u5 = 31 };
const Options = struct {
    schedule: [16]PromptSchedule = undefined,
    schedule_len: usize = 0,
    generated: usize,
    repeats: usize,
    cache_mib: u64,
    mode: Mode,
    draft_depth: DraftDepth = .double,
    context: usize = 2048,
    /// Another precision of the lookup table, in place of the second shard.
    table: ?[*:0]const u8 = null,
    kv_hot: ?usize = null,
    profile: enum { none, run, decode } = .none,
    host_profile: bool = false,
    parallel_ple: bool = false,
    prefetch_ple: bool = false,
    batched_ple: bool = false,
    check_ple: bool = false,
    random_ple: bool = false,
    pread_embeddings: bool = false,
    tiled_attention: bool = false,
    batched_attention: bool = false,
    wide_softmax: bool = false,
    mirror_kv: bool = false,
    bulk_prefill: bool = false,
    bulk_rows: u32 = native.bulk_prefill_tokens,
    bulk_projections: bool = false,
    bulk_mma: bool = false,
    bulk_hc: bool = false,
    bulk_attention: bool = false,
    bulk_ple: bool = false,
    bulk_draft: bool = false,
    bulk_index: bool = false,
    fused_hc: bool = false,
    stage_experts: bool = false,
    prompt_panels: bool = false,
    prompt_tensor: bool = false,
    score_rows: bool = false,
    /// For checks: odd runs end their first prompt chunk here, padded.
    split_prompt: usize = 0,
    /// Kernel code and launch slots in GPU memory; `alternate` turns it on
    /// for odd runs only, to compare within one load.
    near: enum { on, off, alternate } = .on,
    /// For checks, a digit a run: 1 near code and slots, 2 row-by-row
    /// decode attention, 4 every dispatch waits for the one before.
    run_modes: []const u8 = "",
    lookup: bool = false,
    /// Under --serve: states saved in system memory, so that an edited message
    /// does not read the conversation again.
    checkpoints: usize = 8,
    expert_kernels: native.ExpertKernels = .baseline,
    cache_placement: native.CachePlacement = .prefix,
    aged_cache: bool = false,
    persistent_union: bool = false,
    cache_profile: bool = false,
    expert_mma: bool = false,
    expert_mma_prefill_only: bool = false,
    draft_vocabulary: ?u32 = null,
    second_draft_vocabulary: ?u32 = null,
};

fn emitToken(source: gguf.Source, i: usize, token: u32, interactive: bool) !void {
    generated_ids[i] = token;
    var encoded: [512]u8 = undefined;
    var decoded: [512]u8 = undefined;
    const value = try tokenizer.decodeToken(source, &vocab, token, &encoded, &decoded);
    const bytes = decoded[0..value.bytes_written];
    if (interactive) {
        var written: usize = 0;
        while (written < bytes.len) {
            const result: isize = @bitCast(linux.write(1, bytes[written..].ptr, bytes.len - written));
            if (result == -@as(isize, @intFromEnum(linux.E.INTR))) continue;
            if (result <= 0) return error.WriteFailed;
            written += @intCast(result);
        }
    } else out("token {d}: {d} {s}\n", .{ i, token, bytes });
}

var score_loss: [2][max_context]f32 = undefined;
var score_best: [2][max_context]u32 = undefined;
var score_last: [max_context]f32 = undefined;
/// The last two runs' losses by prompt row, and the run each is from
/// (its id + 1): two schedules can cut one prompt into other chunks.
var score_pair: [2][max_context]f32 = undefined;
var score_pair_run: [2][max_context]usize = @splat(@splat(0));

/// The rows both runs of a pair scored, whatever their chunks: the first
/// run's loss, and how far the second's is from it.
fn scorePair(run_id: usize) void {
    if (run_id % 2 == 0) return;
    var rows: usize = 0;
    var base: f64 = 0;
    var drift: f64 = 0;
    var spread: f64 = 0;
    for (score_pair[0], score_pair[1], score_pair_run[0], score_pair_run[1]) |x, y, a, b| {
        if (a != run_id or b != run_id + 1) continue;
        const step = @as(f64, y) - x;
        rows += 1;
        base += x;
        drift += step;
        spread += step * step;
    }
    if (rows == 0) return;
    const n: f64 = @floatFromInt(rows);
    drift /= n;
    out("pair {d} rows={d} first_loss={d:.5} drift={d:.5} se={d:.5}\n", .{ run_id / 2, rows, base / n, drift, @sqrt(@max(0, spread / n - drift * drift) / n) });
}

/// How well the last prompt chunk predicts its own tokens, and how far that
/// is from the first run (another schedule on the same prompt).
fn scoreChunk(run_id: usize, first: usize, next: []const u32) !void {
    const loss = score_loss[@intFromBool(run_id != 0)][first..][0..next.len];
    const best = score_best[@intFromBool(run_id != 0)][first..][0..next.len];
    try executor.scoreRows(next, next.len, loss, best);
    var total: f64 = 0;
    var right: usize = 0;
    var same: usize = 0;
    var moved: f64 = 0;
    for (loss, best, next, score_loss[if (run_id == 0) 1 else 0][first..][0..next.len], score_best[if (run_id == 0) 1 else 0][first..][0..next.len]) |x, top, target, y, other| {
        total += x;
        right += @intFromBool(top == target);
        same += @intFromBool(top == other);
        moved += @abs(x - y);
    }
    const n: f64 = @floatFromInt(next.len);
    var changed: usize = 0;
    var drift: f64 = 0;
    var spread: f64 = 0;
    for (loss, score_last[first..][0..next.len]) |x, y| {
        changed += @intFromBool(x != y);
        const step = @as(f64, x) - y;
        drift += step;
        spread += step * step;
    }
    drift /= n;
    const deviation = @sqrt(@max(0, spread / n - drift * drift) / n);
    @memcpy(score_last[first..][0..next.len], loss);
    @memcpy(score_pair[run_id % 2][first..][0..next.len], loss);
    @memset(score_pair_run[run_id % 2][first..][0..next.len], run_id + 1);
    out("score {d} first={d} rows={d} loss={d:.5} right={d}", .{ run_id, first, next.len, total / n, right });
    if (run_id != 0) out(" same_as_first={d} mean_move={d:.5} changed_from_last={d} drift={d:.5} se={d:.5}", .{ same, moved / n, changed, drift, deviation });
    out("\n", .{});
}

/// What the app is told of a lookup table that can not be used; the log says
/// what exactly it was.
fn missingTable(err: anyerror) error{LookupTableMissing} {
    out("lookup table: {s}\n", .{@errorName(err)});
    return error.LookupTableMissing;
}
fn wrongTable(err: anyerror) error{LookupTableWrong} {
    out("lookup table: {s}\n", .{@errorName(err)});
    return error.LookupTableWrong;
}

fn run(first: [*:0]const u8, second: [*:0]const u8, prompt: []const u8, options: Options) !void {
    const mode = options.mode;
    const context = options.context;
    const kv_hot = options.kv_hot orelse context;
    const generated = options.generated;
    const repeats = options.repeats;
    const lookup = options.lookup;
    const hybrid = mode == .@"mtp-chain-hybrid" or mode == .@"audit-chain-hybrid";
    const lazy = mode == .@"mtp-chain-lazy" or mode == .@"audit-chain-lazy" or hybrid;
    const audit = mode == .audit or mode == .@"audit-demand" or mode == .@"audit-shortlist" or mode == .@"audit-chain" or mode == .@"audit-chain-lazy" or mode == .@"audit-chain-hybrid";
    const chain = mode == .@"mtp-chain" or mode == .@"audit-chain" or lazy;
    const shortlist = chain or mode == .@"mtp-shortlist" or mode == .@"audit-shortlist";
    const draft_enabled = shortlist or mode == .mtp or mode == .@"draft-probe" or audit;
    const adaptive = shortlist or mode == .adaptive or mode == .mtp or mode == .@"draft-probe" or mode == .audit;
    const full_resident = mode == .resident or adaptive;
    const interactive = std.mem.eql(u8, prompt, "--interactive");
    if (interactive and (audit or options.profile != .none or options.host_profile or mode == .@"draft-probe")) return error.IncompatibleInteractiveMode;
    const serve = std.mem.eql(u8, prompt, "--serve");
    if (serve and (audit or options.profile != .none or options.host_profile or options.run_modes.len != 0 or options.split_prompt != 0 or options.score_rows or mode == .@"draft-probe")) return error.IncompatibleInteractiveMode;
    if (lookup and !chain) return error.LookupRequiresChainedVerification;
    const a = try Mapping.open(first);
    defer a.close();
    const b = Mapping.open(options.table orelse second) catch |err| return if (options.table != null) missingTable(err) else err;
    defer b.close();
    var split: gguf.SplitSource(2) = .{};
    try split.init(&.{ a.source(), b.source() });
    split.parseIndex(capacity, &index, &scratch) catch |err| return if (options.table != null) wrongTable(err) else err;
    var loading: LoadingSource = .{ .inner = split.source(), .telling = serve };
    defer loading.pool.stop();
    const source = loading.source();
    var embedding_split: gguf.SplitSource(2) = .{};
    if (options.pread_embeddings) try embedding_split.init(&.{ a.preadSource(), b.preadSource() });
    qwen.bind(source, &index, &plan) catch |err| return if (options.table != null) wrongTable(err) else err;
    if (options.table) |path| {
        // A format that is not read here is told now, not at the first word.
        const table = index.tensors[plan.ple_embedding];
        const row = quant.ggmlRowBytes(table.ggml_type, qwen.ple_width) catch |err| return wrongTable(err);
        out("lookup table {s}: type {d}, {d} bytes a row, {d} rows\n", .{ path, table.ggml_type, row, table.dimensions[1] });
    }
    if (options.random_ple) {
        const table = index.tensors[plan.ple_embedding];
        const bytes = source.view(table.file_offset, @intCast(table.byte_size), 1) orelse return error.PleMappingUnavailable;
        if (!mapped_gguf.adviseRandom(bytes)) return error.PleAdviceFailed;
    }
    try vocab.build(source, index.summary.tokenizer_tokens);
    try merges.build(source, index.summary.tokenizer_merges, &vocab);
    const ring = try writable(dxg.gpu.RING_BYTES);
    defer _ = linux.munmap(ring.ptr, ring.len);
    var arena_bytes: usize = if (adaptive) 10 << 30 else if (full_resident) 4 << 30 else 128 << 20;
    if (kv_hot < context) {
        const host_row = 2 * qwen.kv_heads * qwen.head_size * 9 / 8;
        const layers = qwen.trunk_layers + @as(usize, @intFromBool(draft_enabled));
        for (plan.layers[0..layers]) |layer| {
            if (!layer.recurrent) arena_bytes += std.mem.alignForward(usize, (context - kv_hot) * host_row, 4096) + 8192;
        }
    }
    const arena = try writable(arena_bytes);
    defer _ = linux.munmap(arena.ptr, arena.len);
    var g: dxg.Gpu = .{};
    try g.open(.{ .name = "zpm-qwen4" });
    defer g.close();
    if (nvidia.chips.smOfPci(g.ids.device) != .sm_120) return error.RequiresSM120;
    var channel: dxg.Channel = .{};
    try channel.open(&g, ring, .{ .name = "zpm-qwen4" });
    defer channel.close();
    var sys: dxg.DxgDevice = undefined;
    sys.init(&g, &channel, arena);
    var vram: dxg.VramDevice = undefined;
    vram.init(&g, &channel);
    var caps = gpu.nvidia_device.rtx5070(8 << 30);
    caps.max_run = native.run_capacity;
    const dev = gpu.nvidia_device.over(&adapter, sys.device(), sys.device(), caps);
    defer adapter.release();
    adapter.gpu_only = vram.device();
    out("Loading native Qwen4: {d} layers, {d} MiB expert-cache budget, context {d}\n", .{ qwen.trunk_layers, options.cache_mib, context });
    const load_start = nowNs();
    // The pool grants up to half its budget, the caller included.
    try loading.pool.start(7, 32, null);
    const scheduler: cpu.Scheduler = .{ .context = &cpu_pool, .run = lanes.LanePool(16).runOpaque };
    defer if (hybrid or options.parallel_ple) cpu_pool.stop();
    if (hybrid or options.parallel_ple) {
        const cpu_count = std.Thread.getCpuCount() catch 12;
        const helpers: usize = if (hybrid) 16 else 7;
        try cpu_pool.start(@min(helpers, cpu_count -| 1), cpu_count, null);
    }
    if (hybrid) try cpu_runner.init(scheduler);
    executor.init(dev, source, &index, &plan, &work, options.cache_mib << 20, full_resident, adaptive, draft_enabled, chain, if (hybrid) &cpu_runner else null, context, options.expert_kernels, options.tiled_attention, options.batched_attention, options.wide_softmax, options.bulk_prefill, options.bulk_projections, options.bulk_mma, options.bulk_hc, kv_hot, options.mirror_kv, options.bulk_rows, options.cache_placement, options.expert_mma, options.expert_mma_prefill_only, options.bulk_attention, options.bulk_ple, options.aged_cache, options.persistent_union, options.bulk_draft, options.bulk_index, options.fused_hc, options.stage_experts, options.prompt_panels, options.prompt_tensor) catch |err| {
        out("native initialization failed at {s} kernel={s} layer={d}\n", .{
            @tagName(work.init_stage),
            if (work.init_kernel) |tag| @tagName(tag) else "-",
            if (work.init_layer) |layer| @as(i32, @intCast(layer)) else -1,
        });
        return err;
    };
    errdefer if (adapter.lost != 0) if (g.fault()) |f| {
        out("fault execution={d} va=0x{x} stage={d} flags=0x{x} code=0x{x}\n", .{ f.execution, f.va, f.stage, f.flags, f.code });
        if (executor.bufferBelow(f.va)) |hit| out("fault below={s} layer={d} start=0x{x} bytes={d} past_start={d}\n", .{ hit.name, hit.layer, hit.buffer.gpu, hit.buffer.bytes, f.va - hit.buffer.gpu });
        if (adapter.near) |n| out("fault near code=0x{x} slots=0x{x}\n", .{ n.code.va, n.slots.va });
        for (executor.lastTags(), 0..) |tag, i| out("fault dispatch {d} {s}\n", .{ i, @tagName(tag) });
    };
    if (options.near != .off) {
        const near = try adapter.keepNear(&executor.programs, &executor.programs[@intFromEnum(native.Kernel.copy)].?);
        var code_bytes: usize = 0;
        for (executor.programs) |program| code_bytes += if (program) |p| p.bin.code.len else 0;
        out("near code={d} bytes={d}\n", .{ @intFromBool(near), code_bytes });
        if (options.profile != .none) for (executor.programs, 0..) |program, i| {
            if (program) |p| out("code {s} bytes={d}\n", .{ @tagName(@as(native.Kernel, @enumFromInt(i))), p.bin.code.len });
        };
    }
    defer executor.deinit();
    if (options.parallel_ple) executor.ple_scheduler = scheduler;
    executor.batched_ple = options.batched_ple;
    executor.check_ple = options.check_ple;
    if (options.pread_embeddings) executor.buffered_embeddings = embedding_split.source();
    if (options.prefetch_ple) try executor.startPlePrefetch();
    if (options.host_profile) executor.host_clock = &nowNs;
    if (shortlist) executor.draft_vocabulary = 32768;
    if (options.draft_vocabulary) |limit| executor.draft_vocabulary = limit;
    executor.second_draft_vocabulary = options.second_draft_vocabulary;
    executor.lazy_draft_kv = lazy;
    loading.finish();
    out("ready load={d:.3}s dense_bytes={d} cache_bytes={d}\n", .{ @as(f64, @floatFromInt(nowNs() - load_start)) / 1e9, executor.stats.dense_bytes, executor.stats.cache_bytes });
    if (serve) {
        adapter.near_on = options.near == .on;
        const dialect = chat.detect(try chat.readTemplate(a.source(), &template_text)) orelse return error.UnknownChatTemplate;
        var codec: ServeCodec = .{ .source = source, .vocabulary = &vocab, .merges = &merges };
        var backend: ServeBackend = .{
            .bulk = options.bulk_prefill,
            .chain = chain,
            .drafts = draft_enabled,
            .speculate = mode == .mtp or mode == .@"mtp-shortlist" or chain,
            .lookup = lookup,
            .depth = options.draft_depth,
            .end_token = vocab.lookup(source, "<|im_end|>"),
            // (a mirrored cache is not known to be kept by place)
            .room = if (options.mirror_kv) 0 else options.checkpoints,
        };
        try serve_server.init(&backend, &codec, &serve_host, .{
            .model = modelName(std.mem.span(first)),
            .context = context,
            .load_ms = (nowNs() - load_start) / std.time.ns_per_ms,
            .dialect = dialect,
        });
        serve_ready = true;
        return serve_server.run();
    }
    const stream = interactive or std.mem.eql(u8, prompt, "--stdin");
    const token_mode = std.mem.startsWith(u8, prompt, "--token=");
    const end_token = if (interactive) vocab.lookup(source, "<|im_end|>") else null;
    const eos = if (interactive) vocab.lookup(source, "<|endoftext|>") else null;
    var input: Input = .{};
    var audit_prompt: u64 = 0;
    if (audit and repeats % 2 != 0) return error.AuditRequiresPairedRuns;
    if (options.profile == .run and !executor.beginProfile()) return error.ProfilingUnavailable;
    var run_id: usize = 0;
    while (interactive or run_id < repeats) : (run_id += 1) {
        if (interactive) out("> ", .{});
        const item = if (stream) (try input.next()) orelse {
            if (!interactive) return error.MissingPrompt;
            out("\n", .{});
            break;
        } else prompt;
        if (run_id != 0) try executor.reset();
        adapter.near_on = options.near == .on or (options.near == .alternate and run_id % 2 == 1);
        if (options.run_modes.len != 0) {
            const bits = options.run_modes[run_id % options.run_modes.len] - '0';
            adapter.near_on = bits & 1 != 0;
            executor.tile_attention = bits & 2 == 0;
            adapter.barrier_all = bits & 4 != 0;
            out("mode {d} near={d} tile={d} serial={d}\n", .{ run_id, bits & 1, @intFromBool(bits & 2 == 0), (bits >> 2) & 1 });
        }
        var draft_depth = options.draft_depth;
        if (options.schedule_len != 0) {
            const schedule = options.schedule[run_id % options.schedule_len];
            try executor.selectPromptSchedule(schedule.bulk, schedule.experts, schedule.mirror, schedule.tensor, schedule.tensor_prefill_only, schedule.attention, schedule.bulk_ple, schedule.persistent_union, schedule.bulk_draft, schedule.bulk_index, schedule.fused_hc, schedule.stage_experts, schedule.prompt_panels, schedule.prompt_tensor);
            executor.tensor_parts = @bitCast(schedule.tensor_parts);
            executor.ple_prefetch_active = schedule.prefetch;
            draft_depth = schedule.depth;
            const tensor_mode: u32 = if (!schedule.tensor) 0 else if (schedule.tensor_prefill_only) 2 else 1;
            out("prompt schedule {d} bulk={d} experts={d} mirror={d} mma={d} attention={d} prefetch={d} bulk_ple={d} persistent={d} depth={s} draft_bulk={d} index_bulk={d} fused_hc={d} stage_experts={d} prompt_panels={d} prompt_tensor={d}\n", .{run_id, schedule.bulk, schedule.experts, @as(u32, @intFromBool(schedule.mirror)), tensor_mode, @as(u32, @intFromBool(schedule.attention)), @as(u32, @intFromBool(schedule.prefetch)), @as(u32, @intFromBool(schedule.bulk_ple)), @as(u32, @intFromBool(schedule.persistent_union)), @tagName(schedule.depth), @as(u32,@intFromBool(schedule.bulk_draft)), @as(u32,@intFromBool(schedule.bulk_index)), @as(u32,@intFromBool(schedule.fused_hc)), @as(u32,@intFromBool(schedule.stage_experts)), @as(u32,@intFromBool(schedule.prompt_panels)), @as(u32,@intFromBool(schedule.prompt_tensor))});
        }
        const count = if (token_mode) count: {
            tokens[0] = try std.fmt.parseInt(u32, item[8..], 10);
            break :count 1;
        } else try tokenizer.encodeChatTurn(source, &vocab, &merges, "", item, true, &tokens);
        if (count == 0 or generated == 0 or generated > context or count > context - generated) {
            if (!interactive) return error.ContextCapacity;
            out("Prompt and completion must fit within {d} tokens.\n", .{context});
            continue;
        }
        const before = if (interactive) native.Stats{} else try executor.readStats();
        if (options.host_profile) reportVram(&g, run_id, "start");
        const start = nowNs();
        const request_cpu_start = cpuNs();
        var token: u32 = 0;
        var next_input: usize = 0;
        if (options.bulk_prefill) {
            while (executor.nextSpan(count - next_input)) |span| {
                const cut = options.split_prompt != 0 and run_id % 2 == 1 and next_input == 0 and options.split_prompt < count;
                const end = next_input + if (cut) options.split_prompt else span.tokens;
                const rows = if (cut) @TypeOf(executor).gridRows(end) else span.rows;
                if (options.score_rows) out("span {d} first={d} tokens={d} rows={d}\n", .{ run_id, next_input, end - next_input, rows });
                token = try executor.prefillPadded(tokens[next_input..end], rows, end == count);
                if (options.score_rows and end - next_input >= 192) try scoreChunk(run_id, next_input, tokens[next_input + 1 .. @min(end + 1, count)]);
                next_input = end;
            }
        }
        if (chain) {
            while (next_input + 2 < count) : (next_input += 3) {
                token = try executor.prefillTriplet(tokens[next_input..][0..3].*, next_input + 3 == count);
            }
        }
        if (executor.pair_enabled) {
            while (next_input + 1 < count) : (next_input += 2) {
                token = try executor.prefillPair(tokens[next_input], tokens[next_input + 1], next_input + 2 == count);
            }
        }
        while (next_input < count) : (next_input += 1) {
            const id = tokens[next_input];
            if (draft_enabled) _ = try executor.draft(id, false);
            token = try executor.step(id, next_input + 1 == count);
        }
        const prefill = nowNs();
        if (token_mode) topLogits(try executor.readLogits());
        if (options.profile == .decode and !executor.beginProfile()) return error.ProfilingUnavailable;
        const decode_wall = wallNs();
        const decode_start = nowNs();
        const prefill_stats = executor.stats;
        var accepted: usize = 0;
        var proposals: usize = 0;
        var lookup_proposed: usize = 0;
        var lookup_accepted: usize = 0;
        var model_draft_first: usize = 0;
        var model_draft_second: usize = 0;
        var first_accepted: usize = 0;
        var second_accepted: usize = 0;
        var first_draft_ns: u64 = 0;
        var second_draft_ns: u64 = 0;
        var verification_ns: u64 = 0;
        if (mode == .mtp or mode == .@"mtp-shortlist" or (chain and !audit) or (audit and run_id % 2 == 1)) {
            if (lookup) lookup_draft.reset();
            var emitted: usize = 0;
            var depth_controller: DepthController = .{};
            decode: while (emitted < generated) {
                if (interactive and (token == end_token or token == eos)) break;
                try emitToken(source, emitted, token, interactive);
                if (lookup) tokens[count + emitted] = token;
                emitted += 1;
                if (emitted == generated) break;
                if (generated - emitted == 1) {
                    token = try executor.step(token, true);
                    continue;
                }
                const cached = if (chain and generated - emitted >= 2 and lookup) lookup_draft.propose(tokens[0 .. count + emitted]) else null;
                const adapt = chain and draft_depth == .adaptive and cached == null and generated - emitted >= 2;
                const use_double = chain and generated - emitted >= 2 and (cached != null or draft_depth == .double or (adapt and depth_controller.choose()));
                const depth_start = if (adapt) nowNs() else 0;
                if (use_double) {
                    const proposed = cached orelse from_model: {
                        const first_start = if (options.host_profile) nowNs() else 0;
                        const first_draft = try executor.draft(token, true);
                        const second_start = if (options.host_profile) nowNs() else 0;
                        const second_draft = try executor.draftNext(first_draft);
                        if (options.host_profile) {
                            first_draft_ns += second_start - first_start;
                            second_draft_ns += nowNs() - second_start;
                        }
                        model_draft_first += 1;
                        model_draft_second += 1;
                        break :from_model .{ first_draft, second_draft };
                    };
                    const verify_start = if (options.host_profile) nowNs() else 0;
                    const verified = if (cached == null)
                        try executor.verifyTriplet(token, proposed)
                    else from_history: {
                        const result = try executor.verifyLookupTriplet(token, proposed);
                        lookup_proposed += proposed.len;
                        lookup_accepted += result.accepted;
                        break :from_history result;
                    };
                    if (options.host_profile) verification_ns += nowNs() - verify_start;
                    if (adapt) depth_controller.observe(true, nowNs() - depth_start, 1 + verified.accepted);
                    proposals += 2;
                    accepted += verified.accepted;
                    if (cached == null) {
                        first_accepted += @intFromBool(verified.accepted >= 1);
                        second_accepted += @intFromBool(verified.accepted == 2);
                    }
                    for (proposed[0..verified.accepted]) |id| {
                        if (interactive and (id == end_token or id == eos)) break :decode;
                        try emitToken(source, emitted, id, interactive);
                        if (lookup) tokens[count + emitted] = id;
                        emitted += 1;
                    }
                    token = verified.token;
                } else {
                    const first_start = if (options.host_profile) nowNs() else 0;
                    const proposal = try executor.draft(token, true);
                    const verify_start = if (options.host_profile) nowNs() else 0;
                    const verified = try executor.verifyPair(token, proposal);
                    if (options.host_profile) {
                        first_draft_ns += verify_start - first_start;
                        verification_ns += nowNs() - verify_start;
                    }
                    if (adapt) depth_controller.observe(false, nowNs() - depth_start, 1 + @as(usize, @intFromBool(verified.accepted)));
                    model_draft_first += 1;
                    first_accepted += @intFromBool(verified.accepted);
                    proposals += 1;
                    if (verified.accepted) {
                        if (interactive and (proposal == end_token or proposal == eos)) break;
                        try emitToken(source, emitted, proposal, interactive);
                        if (lookup) tokens[count + emitted] = proposal;
                        accepted += 1;
                        emitted += 1;
                    }
                    token = verified.token;
                }
            }
        } else {
            for (0..generated) |i| {
                if (i != 0) token = try executor.step(token, true);
                if (interactive and (token == end_token or token == eos)) break;
                if (mode == .@"draft-probe" and i + 1 < generated) out("draft {d}: {d}\n", .{ i + 1, try executor.draft(token, true) });
                try emitToken(source, i, token, interactive);
            }
        }
        const finished = nowNs();
        const finish_wall = wallNs();
        const decode_stats = executor.stats;
        const request_cpu = cpuNs() - request_cpu_start;
        if (options.profile == .decode) {
            for (executor.endProfile(), 0..) |entry, i| {
                if (entry.dispatches == 0) continue;
                const tag: native.Kernel = @enumFromInt(i);
                out("profile decode {d} {s} dispatches={d} ms={d:.3}\n", .{
                    run_id, @tagName(tag), entry.dispatches, @as(f64, @floatFromInt(entry.ns)) / 1e6,
                });
            }
        }
        if (interactive) {
            out("\n", .{});
            continue;
        }
        const after = try executor.readStats();
        if (audit) {
            const prompt_hash = std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(tokens[0..count]));
            if (run_id % 2 == 0) {
                audit_prompt = prompt_hash;
                @memcpy(audit_ids[0..generated], generated_ids[0..generated]);
            } else {
                if (audit_prompt != prompt_hash) return error.AuditRequiresIdenticalPrompts;
                for (audit_ids[0..generated], generated_ids[0..generated], 0..) |expected, actual, i| {
                    if (expected == actual) continue;
                    out("audit mismatch at token {d}, target {d}, speculative {d}\n", .{ i, expected, actual });
                    return error.SpeculativeParity;
                }
                out("audit matched all {d} tokens with {d} accepted and {d} rejected proposals\n", .{ generated, accepted, proposals - accepted });
            }
        }
        const decode = if (generated > 1) @as(f64, @floatFromInt(generated - 1)) * 1e9 / @as(f64, @floatFromInt(finished - decode_start)) else 0;
        if (options.score_rows) scorePair(run_id);
        out("run {d} pp={d:.3} tg={d:.3} prompt={d} generated={d} hits={d} misses={d} uploaded={d} ids={x} proposed={d} accepted={d} lookup_proposed={d} lookup_accepted={d} ple_hits={d} ple_misses={d} request_cpu_ns={d} decode_elapsed_ns={d} decode_wall_ns={d} finish_wall_ns={d}\n", .{
            run_id, @as(f64, @floatFromInt(count)) * 1e9 / @as(f64, @floatFromInt(prefill - start)), decode, count, generated,
            after.hits - before.hits, after.misses - before.misses, after.uploaded_bytes - before.uploaded_bytes,
            std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(generated_ids[0..generated])), proposals, accepted, lookup_proposed, lookup_accepted, after.ple_hits - before.ple_hits, after.ple_misses - before.ple_misses, request_cpu, finished - decode_start, decode_wall, finish_wall,
        });
        if (options.cache_profile) for (after.layers, before.layers, 0..) |current_cache, previous_cache, layer| {
            if (current_cache.slots == 0) continue;
            out("cache {d} layer={d} slots={d} device={d} accesses={d} misses={d} uploaded={d}\n", .{
                run_id, layer, current_cache.slots, @as(u32, @intFromBool(current_cache.device_resident)), current_cache.accesses -% previous_cache.accesses, current_cache.misses -% previous_cache.misses, current_cache.uploaded_bytes - previous_cache.uploaded_bytes,
            });
        };
        if (options.host_profile) reportVram(&g, run_id, "end");
        if (options.host_profile) out("host {d} prefill_lookup_ns={d} prefill_gpu_ns={d} decode_lookup_ns={d} decode_gpu_ns={d} bulk_expert_tiles={d} prefill_token_lookup_ns={d} decode_token_lookup_ns={d} bulk_expert_eight_tiles={d} bulk_expert_sixteen_tiles={d} bulk_expert_resident_tiles={d} bulk_attention_layers={d} decode_ple_prefetched={d} bulk_ple_layers={d} bulk_draft_rows={d} bulk_index_pools={d} bulk_expert_resident_wide_tiles={d} bulk_expert_resident_long_tiles={d} bulk_expert_resident_extended_tiles={d} bulk_expert_compact_tiles={d} bulk_attention_panel_rows={d}\n", .{
            run_id, prefill_stats.host_lookup_ns - before.host_lookup_ns, prefill_stats.gpu_submission_ns - before.gpu_submission_ns,
            decode_stats.host_lookup_ns - prefill_stats.host_lookup_ns, decode_stats.gpu_submission_ns - prefill_stats.gpu_submission_ns,
            prefill_stats.bulk_expert_tiles - before.bulk_expert_tiles,
            prefill_stats.token_lookup_ns - before.token_lookup_ns, decode_stats.token_lookup_ns - prefill_stats.token_lookup_ns,
            prefill_stats.bulk_expert_eight_tiles - before.bulk_expert_eight_tiles,
            prefill_stats.bulk_expert_sixteen_tiles - before.bulk_expert_sixteen_tiles,
            prefill_stats.bulk_expert_resident_tiles - before.bulk_expert_resident_tiles,
            prefill_stats.bulk_attention_layers - before.bulk_attention_layers,
            decode_stats.ple_prefetched - prefill_stats.ple_prefetched,
            prefill_stats.bulk_ple_layers - before.bulk_ple_layers,
            prefill_stats.bulk_draft_rows - before.bulk_draft_rows,
            prefill_stats.bulk_index_pools - before.bulk_index_pools,
            prefill_stats.bulk_expert_resident_wide_tiles - before.bulk_expert_resident_wide_tiles,
            prefill_stats.bulk_expert_resident_long_tiles - before.bulk_expert_resident_long_tiles,
            prefill_stats.bulk_expert_resident_extended_tiles - before.bulk_expert_resident_extended_tiles,
            prefill_stats.bulk_expert_compact_tiles - before.bulk_expert_compact_tiles,
            prefill_stats.bulk_attention_panel_rows - before.bulk_attention_panel_rows,
        });
        if (options.host_profile and proposals != 0) out("speculation {d} first_drafts={d} first_accepted={d} second_drafts={d} second_accepted={d} first_draft_ns={d} second_draft_ns={d} verification_ns={d}\n", .{
            run_id, model_draft_first, first_accepted, model_draft_second, second_accepted,
            first_draft_ns, second_draft_ns, verification_ns,
        });
    }
    if (options.profile == .run) for (executor.endProfile(), 0..) |entry, i| {
        if (entry.dispatches != 0) out("profile {s} dispatches={d} ms={d:.3}\n", .{ @tagName(@as(native.Kernel, @enumFromInt(i))), entry.dispatches, @as(f64, @floatFromInt(entry.ns)) / 1e6 });
    };
}

fn reportVram(g: *const dxg.Gpu, run_id: usize, phase: []const u8) void {
    const local = g.videoMemoryInfo(.local) catch return;
    const non_local = g.videoMemoryInfo(.non_local) catch return;
    out("vram {d} {s} local_budget={d} local_usage={d} nonlocal_budget={d} nonlocal_usage={d}\n", .{
        run_id, phase, local.budget, local.current_usage, non_local.budget, non_local.current_usage,
    });
}

pub fn main(init: std.process.Init) void {
    const argv = init.minimal.args.vector;
    if (argv.len < 5 or argv.len > 40) {
        // (longer than a line of `out`)
        const usage = "usage: sbai-native-qwen4 <shard1> <shard2> <prompt | --interactive | --serve | --stdin | --token=ID> <generated> [repeats] [cache MiB] [mode] [profile|profile-decode] [context=N] [parallel-ple] [prefetch-ple] [batched-ple] [check-ple] [random-ple] [pread-embeddings] [kernels=baseline|route|swiglu|both|compact|compact_swiglu|compact_four|compact_eight|compact_resident24|compact_resident32|compact_resident96|compact_resident192] [tiled-attention] [batched-attention] [wide-softmax] [mirror-kv] [expert-mma|expert-mma-prefill] [bulk-prefill] [bulk-attention] [bulk-ple] [bulk-draft-kv] [bulk-index] [fused-hc] [stage-experts] [prompt-panels] [prompt-tensor] [score-rows] [split-prompt=N] [aged-cache] [persistent-union] [bulk-rows=N] [prompt-sweep=24x3,96x8,...] [bulk-projections] [bulk-mma] [bulk-hc] [lookup-draft] [checkpoints=N] [kv-hot=N] [host-profile] [cache-profile] [cache-placement=prefix|balanced|recurrent] [draft-depth=single|double|adaptive] [draft-vocab=N] [second-draft-vocab=N] [--table FILE]\n";
        _ = linux.write(2, usage, usage.len);
        linux.exit(2);
    }
    const generated = std.fmt.parseInt(usize, std.mem.span(argv[4]), 10) catch linux.exit(2);
    const repeats = if (argv.len >= 6) std.fmt.parseInt(usize, std.mem.span(argv[5]), 10) catch linux.exit(2) else 1;
    const cache = if (argv.len >= 7) std.fmt.parseInt(u64, std.mem.span(argv[6]), 10) catch linux.exit(2) else 4608;
    if (repeats == 0 or cache < 512 or cache > 6000) linux.exit(2);
    const mode = if (argv.len >= 8) std.meta.stringToEnum(Mode, std.mem.span(argv[7])) orelse linux.exit(2) else .demand;
    var options: Options = .{ .generated = generated, .repeats = repeats, .cache_mib = cache, .mode = mode };
    var naming = false;
    for (argv[@min(argv.len, 8)..]) |arg| {
        const value = std.mem.span(arg);
        if (naming) {
            options.table = arg;
            naming = false;
        } else if (std.mem.eql(u8, value, "--table")) {
            naming = true;
        } else if (std.mem.eql(u8, value, "profile")) {
            options.profile = .run;
        } else if (std.mem.eql(u8, value, "profile-decode")) {
            options.profile = .decode;
        } else if (std.mem.eql(u8, value, "prefetch-ple")) {
            options.prefetch_ple = true;
        } else if (std.mem.eql(u8, value, "parallel-ple")) {
            options.parallel_ple = true;
        } else if (std.mem.eql(u8, value, "batched-ple")) {
            options.parallel_ple = true;
            options.batched_ple = true;
        } else if (std.mem.eql(u8, value, "check-ple")) {
            options.check_ple = true;
        } else if (std.mem.eql(u8, value, "random-ple")) {
            options.random_ple = true;
        } else if (std.mem.eql(u8, value, "pread-embeddings")) {
            options.pread_embeddings = true;
        } else if (std.mem.eql(u8, value, "tiled-attention")) {
            options.tiled_attention = true;
        } else if (std.mem.eql(u8, value, "batched-attention")) {
            options.batched_attention = true;
        } else if (std.mem.eql(u8, value, "wide-softmax")) {
            options.wide_softmax = true;
        } else if (std.mem.eql(u8, value, "mirror-kv")) {
            options.mirror_kv = true;
        } else if (std.mem.eql(u8,value,"stage-experts")) {
            options.stage_experts = true;
        } else if (std.mem.eql(u8,value,"prompt-panels")) {
            options.prompt_panels = true;
        } else if (std.mem.startsWith(u8, value, "run-modes=")) {
            options.run_modes = value["run-modes=".len..];
            for (options.run_modes) |c| if (c < '0' or c > '7') linux.exit(2);
        } else if (std.mem.startsWith(u8, value, "near=")) {
            options.near = std.meta.stringToEnum(@TypeOf(options.near), value["near=".len..]) orelse linux.exit(2);
        } else if (std.mem.startsWith(u8,value,"split-prompt=")) {
            options.split_prompt = std.fmt.parseInt(usize, value["split-prompt=".len..], 10) catch linux.exit(2);
        } else if (std.mem.eql(u8,value,"score-rows")) {
            options.score_rows = true;
        } else if (std.mem.eql(u8,value,"prompt-tensor")) {
            options.prompt_panels = true;
            options.prompt_tensor = true;
        } else if (std.mem.eql(u8,value,"fused-hc")) {
            options.fused_hc = true;
        } else if (std.mem.eql(u8,value,"bulk-index")) {
            options.bulk_prefill = true;
            options.bulk_projections = true;
            options.bulk_hc = true;
            options.bulk_attention = true;
            options.bulk_index = true;
        } else if (std.mem.eql(u8,value,"bulk-draft-kv")) {
            options.bulk_prefill = true;
            options.bulk_projections = true;
            options.bulk_hc = true;
            options.bulk_draft = true;
        } else if (std.mem.eql(u8, value, "bulk-ple")) {
            options.bulk_prefill = true;
            options.bulk_projections = true;
            options.bulk_hc = true;
            options.bulk_ple = true;
        } else if (std.mem.eql(u8, value, "bulk-attention")) {
            options.bulk_prefill = true;
            options.bulk_projections = true;
            options.bulk_hc = true;
            options.bulk_attention = true;
        } else if (std.mem.eql(u8, value, "bulk-prefill")) {
            options.bulk_prefill = true;
        } else if (std.mem.eql(u8, value, "bulk-projections") or std.mem.eql(u8, value, "bulk-mma") or std.mem.eql(u8, value, "bulk-hc")) {
            options.bulk_prefill = true;
            options.bulk_projections = true;
            options.bulk_mma = options.bulk_mma or std.mem.eql(u8, value, "bulk-mma");
            options.bulk_hc = options.bulk_hc or std.mem.eql(u8, value, "bulk-hc");
        } else if (std.mem.eql(u8, value, "lookup-draft")) {
            options.lookup = true;
        } else if (std.mem.eql(u8, value, "host-profile")) {
            options.host_profile = true;
        } else if (std.mem.eql(u8, value, "expert-mma")) {
            options.expert_mma = true;
            options.expert_mma_prefill_only = false;
        } else if (std.mem.eql(u8, value, "expert-mma-prefill")) {
            options.expert_mma = true;
            options.expert_mma_prefill_only = true;
        } else if (std.mem.eql(u8, value, "cache-profile")) {
            options.cache_profile = true;
        } else if (std.mem.eql(u8, value, "persistent-union")) {
            options.persistent_union = true;
        } else if (std.mem.eql(u8, value, "aged-cache")) {
            options.aged_cache = true;
        } else if (std.mem.startsWith(u8, value, "cache-placement=")) {
            options.cache_placement = std.meta.stringToEnum(native.CachePlacement, value["cache-placement=".len..]) orelse linux.exit(2);
        } else if (std.mem.startsWith(u8, value, "checkpoints=")) {
            options.checkpoints = std.fmt.parseInt(usize, value[12..], 10) catch linux.exit(2);
            if (options.checkpoints > 256) linux.exit(2);
        } else if (std.mem.startsWith(u8, value, "context=")) {
            options.context = std.fmt.parseInt(usize, value[8..], 10) catch linux.exit(2);
        } else if (std.mem.startsWith(u8, value, "kv-hot=")) {
            options.kv_hot = std.fmt.parseInt(usize, value[7..], 10) catch linux.exit(2);
        } else if (std.mem.startsWith(u8, value, "prompt-sweep=")) {
            if (options.schedule_len != 0) linux.exit(2);
            var items = std.mem.splitScalar(u8, value["prompt-sweep=".len..], ',');
            while (items.next()) |item| {
                if (options.schedule_len == options.schedule.len) linux.exit(2);
                // (t: all the tensor kernels; t and a base-32 digit: some)
                const marked = item.len > 2 and item[item.len-2] == 't';
                const prompt_tensor = marked or std.mem.endsWith(u8,item,"t");
                const tensor_parts: u5 = if (marked) std.fmt.parseInt(u5,item[item.len-1..],32) catch linux.exit(2) else 31;
                const prompt_panels = prompt_tensor or std.mem.endsWith(u8,item,"b");
                const panel_shape = if (marked) item[0..item.len-2] else if (prompt_panels) item[0..item.len-1] else item;
                const stage_experts = std.mem.endsWith(u8,panel_shape,"g");
                const stage_shape = if (stage_experts) panel_shape[0..panel_shape.len-1] else panel_shape;
                const fused_hc = std.mem.endsWith(u8,stage_shape,"h");
                const hc_shape = if (fused_hc) stage_shape[0..stage_shape.len-1] else stage_shape;
                const bulk_index = std.mem.endsWith(u8,hc_shape,"j");
                const index_shape = if (bulk_index) hc_shape[0..hc_shape.len-1] else hc_shape;
                const bulk_draft = std.mem.endsWith(u8,index_shape,"k");
                const draft_shape = if (bulk_draft) index_shape[0..index_shape.len-1] else index_shape;
                const single = std.mem.endsWith(u8, draft_shape, "s");
                const adaptive_depth = std.mem.endsWith(u8, draft_shape, "d");
                const depth_shape = if (single or adaptive_depth) draft_shape[0..draft_shape.len-1] else draft_shape;
                const persistent_union = std.mem.endsWith(u8, depth_shape, "u");
                const ple_shape = if (persistent_union) depth_shape[0..depth_shape.len-1] else depth_shape;
                const bulk_ple = std.mem.endsWith(u8, ple_shape, "l");
                const prefetch_shape = if (bulk_ple) ple_shape[0..ple_shape.len - 1] else ple_shape;
                const prefetch = std.mem.endsWith(u8, prefetch_shape, "f");
                const attention_shape = if (prefetch) prefetch_shape[0..prefetch_shape.len - 1] else prefetch_shape;
                const attention = std.mem.endsWith(u8, attention_shape, "a");
                const tensor_shape = if (attention) attention_shape[0..attention_shape.len - 1] else attention_shape;
                const tensor_prefill_only = std.mem.endsWith(u8, tensor_shape, "p");
                const tensor = tensor_prefill_only or std.mem.endsWith(u8, tensor_shape, "e");
                const core_shape = if (tensor) tensor_shape[0..tensor_shape.len - 1] else tensor_shape;
                const mirror = std.mem.endsWith(u8, core_shape, "m");
                const shape = if (mirror) core_shape[0..core_shape.len - 1] else core_shape;
                const separator = std.mem.indexOfScalar(u8, shape, 'x') orelse linux.exit(2);
                const bulk = std.fmt.parseInt(u32, shape[0..separator], 10) catch linux.exit(2);
                const experts = std.fmt.parseInt(u32, shape[separator + 1..], 10) catch linux.exit(2);
                if (!native.validBulkRows(bulk) or (experts != 3 and experts != 4 and experts != 8 and experts != 24 and experts != 32 and experts != 96 and experts != 192) or ((experts == 32 or experts == 96 or experts == 192) and bulk % experts != 0)) linux.exit(2);
                options.schedule[options.schedule_len] = .{.bulk = bulk, .experts = experts, .mirror = mirror, .tensor = tensor, .tensor_prefill_only = tensor_prefill_only, .attention = attention, .prefetch = prefetch, .bulk_ple = bulk_ple, .persistent_union = persistent_union, .depth = if (single) .single else if (adaptive_depth) .adaptive else .double, .bulk_draft = bulk_draft, .bulk_index = bulk_index, .fused_hc = fused_hc, .stage_experts = stage_experts, .prompt_panels = prompt_panels, .prompt_tensor = prompt_tensor, .tensor_parts = tensor_parts};
                options.schedule_len += 1;
            }
        } else if (std.mem.startsWith(u8, value, "bulk-rows=")) {
            options.bulk_rows = std.fmt.parseInt(u32, value["bulk-rows=".len..], 10) catch linux.exit(2);
            if (!native.validBulkRows(options.bulk_rows)) linux.exit(2);
        } else if (std.mem.startsWith(u8, value, "kernels=")) {
            options.expert_kernels = std.meta.stringToEnum(native.ExpertKernels, value[8..]) orelse linux.exit(2);
        } else if (std.mem.startsWith(u8, value, "draft-depth=")) {
            options.draft_depth = std.meta.stringToEnum(DraftDepth, value["draft-depth=".len..]) orelse linux.exit(2);
        } else if (std.mem.startsWith(u8, value, "draft-vocab=")) {
            const count = std.fmt.parseInt(u32, value[12..], 10) catch linux.exit(2);
            if (count == 0 or count > qwen.vocabulary or count % 16 != 0) linux.exit(2);
            options.draft_vocabulary = count;
        } else if (std.mem.startsWith(u8, value, "second-draft-vocab=")) {
            const count = std.fmt.parseInt(u32, value[19..], 10) catch linux.exit(2);
            if (count == 0 or count > qwen.vocabulary or count % 16 != 0) linux.exit(2);
            options.second_draft_vocabulary = count;
        } else {
            log_fd = 2;
            out("sbai-native-qwen4: unknown option {s}\n", .{value});
            linux.exit(2);
        }
    }
    if (naming) {
        log_fd = 2;
        out("sbai-native-qwen4: --table needs a file\n", .{});
        linux.exit(2);
    }
    const context = options.context;
    if (context == 0 or context > max_context or generated == 0 or generated > context) linux.exit(2);
    if (options.schedule_len != 0) {
        if (!options.bulk_hc or std.mem.eql(u8, std.mem.span(argv[3]), "--interactive") or (options.expert_kernels != .compact_eight and options.expert_kernels != .compact_resident24 and options.expert_kernels != .compact_resident32 and options.expert_kernels != .compact_resident96 and options.expert_kernels != .compact_resident192)) linux.exit(2);
        for (options.schedule[0..options.schedule_len]) |schedule| {
            options.bulk_rows = @max(options.bulk_rows, schedule.bulk);
            options.mirror_kv = options.mirror_kv or schedule.mirror;
            options.expert_mma = options.expert_mma or schedule.tensor;
            options.bulk_attention = options.bulk_attention or schedule.attention;
            options.prefetch_ple = options.prefetch_ple or schedule.prefetch;
            options.bulk_ple = options.bulk_ple or schedule.bulk_ple;
            options.bulk_draft = options.bulk_draft or schedule.bulk_draft;
            options.bulk_index = options.bulk_index or schedule.bulk_index;
            options.fused_hc = options.fused_hc or schedule.fused_hc;
            options.stage_experts = options.stage_experts or schedule.stage_experts;
            options.prompt_panels = options.prompt_panels or schedule.prompt_panels;
            options.prompt_tensor = options.prompt_tensor or schedule.prompt_tensor;
            options.persistent_union = options.persistent_union or schedule.persistent_union;
        }
    }
    if (!options.bulk_prefill and options.bulk_rows != native.bulk_prefill_tokens) linux.exit(2);
    const device_context = options.kv_hot orelse context;
    if (device_context == 0 or device_context > context or (device_context != context and context <= qwen.indexer_top_k)) linux.exit(2);
    const serve = std.mem.eql(u8, std.mem.span(argv[3]), "--serve");
    if (serve) {
        if (options.schedule_len != 0) linux.exit(2);
        log_fd = 2;
        serveEvent(.{ .loading = 0 }) catch linux.exit(1);
    }
    run(argv[1], argv[2], std.mem.span(argv[3]), options) catch |err| {
        // Once it serves, the server has said what went wrong.
        if (serve and !serve_ready) serveEvent(.{ .failed = .{ .id = null, .code = protocol.code.load_failed, .message = @errorName(err) } }) catch {};
        out("sbai-native-qwen4: {s} (DXG call {x}, status {d})\n", .{ @errorName(err), dxg.kmt.last_nr, dxg.kmt.last_status });
        linux.exit(1);
    };
}
