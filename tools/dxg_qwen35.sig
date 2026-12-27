const std = @import("std");
const linux = std.os.linux;
const dxg = @import("dxg");
const gpu = @import("gpu");
const nvidia = @import("nvidia");
const gguf = @import("gguf");
const native = @import("qwen35_any");
const tokenizer = @import("tokenizer");
const ti = @import("tokenizer_index");
const tensor_capacity = 2048;
const context = 2048;
var executor: native.Executor(tensor_capacity) = undefined;
var work: native.Work = undefined;
var vocab: ti.VocabularyIndex(262144, 524288) = undefined;
var merges: ti.MergeIndex(524288, 512) = undefined;
var tokens: [context]u32 = undefined;
var expected_logits: [262144]f32 = undefined;
var index: gguf.Index(tensor_capacity) = undefined;
var adapter: gpu.nvidia_device.Adapter = .{};
var report_fd: i32 = 1;
fn out(comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    const message = std.fmt.bufPrint(&buf, fmt, args) catch return;
    _ = linux.write(report_fd, message.ptr, message.len);
}

fn map(fd: i32, len: usize, writable: bool) ![]align(4096) u8 {
    const ptr: isize = @bitCast(linux.mmap(null, len, .{ .READ = true, .WRITE = writable }, .{ .TYPE = if (writable) .SHARED else .PRIVATE, .ANONYMOUS = writable }, fd, 0));
    if (ptr < 0) return error.MapFailed;
    const base: [*]align(4096) u8 = @ptrFromInt(@as(usize, @intCast(ptr)));
    return base[0..len];
}

const Memory = struct {
    bytes: []const u8,
    draft: []const u8 = &.{},

    fn readAt(ctx: *const anyopaque, off: u64, dest: []u8) bool {
        const self: *const Memory = @ptrCast(@alignCast(ctx));
        const bytes = if (off >= self.bytes.len) self.draft else self.bytes;
        const local = if (off >= self.bytes.len) off - self.bytes.len else off;
        if (local > bytes.len or dest.len > bytes.len - local) return false;
        @memcpy(dest, bytes[@intCast(local)..][0..dest.len]);
        return true;
    }
};
fn nowNs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}
const Mode = enum { run, run_fast, run_mtp, run_mtp_tensor, tune, tune_aligned, tune_tiled, tune_imma, tune_imma_tiled, tune_tiled_all, tune_mtp, tune_mtp_short, tune_mtp_lanes, tune_mtp_expanded, tune_mtp_weight_lanes, tune_mtp_scheduled, tune_mtp_exact_mma, tune_mtp_cached, tune_mtp_approx, tune_mtp_approx_q6, check_tiles, check_tiles_tiled, check_decode, check_tiles_aligned, check_decode_aligned, check_decode_tiled, check_decode_tiled_all, check_decode_expanded, check_decode_weight_lanes, check_decode_scheduled, check_exact_mma, check_cached_mma, check_lane_approx, check_gdn_vector, check_verify, check_verify_full, check_session };

fn usesMtp(mode: Mode) bool {
    return mode == .run_mtp or mode == .run_mtp_tensor or mode == .tune_mtp or mode == .tune_mtp_short or mode == .tune_mtp_lanes or mode == .tune_mtp_expanded or mode == .tune_mtp_weight_lanes or mode == .tune_mtp_scheduled or mode == .tune_mtp_exact_mma or mode == .tune_mtp_cached or mode == .tune_mtp_approx or mode == .tune_mtp_approx_q6;
}

fn streamsTokens(mode: Mode) bool {
    return mode == .run or mode == .run_fast or mode == .run_mtp or mode == .run_mtp_tensor;
}

const PromptInput = struct {
    chunk: [4096]u8 = undefined,
    line: [16384]u8 = undefined,
    cursor: usize = 0,
    end: usize = 0,

    fn next(self: *PromptInput) !?[]const u8 {
        var len: usize = 0;
        while (true) {
            if (self.cursor == self.end) {
                const read: isize = @bitCast(linux.read(0, &self.chunk, self.chunk.len));
                if (read < 0) return error.PromptReadFailed;
                if (read == 0) return if (len == 0) null else self.line[0..len];
                self.cursor = 0;
                self.end = @intCast(read);
            }
            const ch = self.chunk[self.cursor];
            self.cursor += 1;
            if (ch == '\n') {
                if (len != 0 and self.line[len - 1] == '\r') len -= 1;
                return self.line[0..len];
            }
            if (len == self.line.len) return error.PromptCapacity;
            self.line[len] = ch;
            len += 1;
        }
    }
};

fn run(path: [*:0]const u8, prompt: []const u8, generation: usize, repeats: usize, mode: Mode, draft_path: ?[*:0]const u8) !void {
    const fd: isize = @bitCast(linux.open(path, .{ .ACCMODE = .RDONLY }, 0));
    if (fd < 0) return error.OpenFailed;
    defer _ = linux.close(@intCast(fd));
    const end: isize = @bitCast(linux.lseek(@intCast(fd), 0, linux.SEEK.END));
    if (end <= 0) return error.EmptyModel;
    const mapping = try map(@intCast(fd), @intCast(end), false);
    defer _ = linux.munmap(mapping.ptr, mapping.len);
    var memory = Memory{ .bytes = mapping };
    const source = gguf.Source{ .context = &memory, .size = mapping.len, .read_at = Memory.readAt };
    try gguf.parse(tensor_capacity, source, &index);
    var donor_mapping: ?[]align(4096) u8 = null;
    defer if (donor_mapping) |bytes| { _ = linux.munmap(bytes.ptr, bytes.len); };
    if (draft_path) |draft| {
        const draft_fd: isize = @bitCast(linux.open(draft, .{ .ACCMODE = .RDONLY }, 0));
        if (draft_fd < 0) return error.OpenFailed;
        defer _ = linux.close(@intCast(draft_fd));
        const draft_end: isize = @bitCast(linux.lseek(@intCast(draft_fd), 0, linux.SEEK.END));
        if (draft_end <= 0) return error.EmptyModel;
        donor_mapping = try map(@intCast(draft_fd), @intCast(draft_end), false);
        const donor = Memory{ .bytes = donor_mapping.? };
        var donor_index: gguf.Index(64) = undefined;
        try gguf.parse(64, .{ .context = &donor, .size = donor.bytes.len, .read_at = Memory.readAt }, &donor_index);
        for (donor_index.tensors[0..donor_index.tensor_count]) |tensor| {
            if (!std.mem.startsWith(u8, tensor.nameSlice(), "blk.")) continue;
            if (index.tensor_count == tensor_capacity) return error.TensorCapacity;
            var entry = tensor;
            entry.file_offset += mapping.len;
            index.tensors[index.tensor_count] = entry;
            index.tensor_count += 1;
        }
        memory.draft = donor_mapping.?;
    }
    const combined_source = gguf.Source{ .context = &memory, .size = mapping.len + memory.draft.len, .read_at = Memory.readAt };
    const tiled_all = mode == .tune_tiled_all or mode == .check_decode_tiled_all;
    const expanded = mode == .tune_mtp_expanded or mode == .check_decode_expanded;
    const exact_mma = mode == .tune_mtp_exact_mma or mode == .check_exact_mma;
    const cached_mma = mode == .tune_mtp_cached or mode == .check_cached_mma;
    const approximate_mtp = mode == .tune_mtp_approx or mode == .tune_mtp_approx_q6;
    const lane_approx = approximate_mtp or mode == .check_lane_approx or mode == .run_mtp_tensor;
    const scheduled = exact_mma or cached_mma or lane_approx or mode == .check_gdn_vector or mode == .run_mtp or mode == .tune_mtp_scheduled or mode == .check_decode_scheduled;
    const lane_weights = scheduled or mode == .tune_mtp_weight_lanes or mode == .check_decode_weight_lanes;
    const use_mtp = usesMtp(mode);
    const stream_text = streamsTokens(mode);
    const tiled = lane_weights or expanded or use_mtp or tiled_all or mode == .run_fast or mode == .check_verify_full or mode == .tune_tiled or mode == .tune_imma_tiled or mode == .check_decode_tiled or mode == .check_tiles_tiled;
    const aligned = tiled or mode == .tune_imma or mode == .check_tiles_aligned or mode == .check_decode_aligned or mode == .tune_aligned;
    if (mode == .check_tiles or mode == .check_tiles_tiled or mode == .check_decode or mode == .check_tiles_aligned or mode == .check_decode_aligned or mode == .check_decode_tiled or mode == .check_decode_tiled_all or mode == .check_decode_expanded or mode == .check_decode_weight_lanes or mode == .check_decode_scheduled or mode == .check_exact_mma or mode == .check_cached_mma or mode == .check_lane_approx or mode == .check_gdn_vector or mode == .check_verify or mode == .check_session) {
        index.summary.block_count = @min(index.summary.block_count, 4);
    }
    const ring = try map(-1, dxg.gpu.RING_BYTES, true);
    defer _ = linux.munmap(ring.ptr, ring.len);
    const arena = try map(-1, 128 << 20, true);
    defer _ = linux.munmap(arena.ptr, arena.len);
    var g: dxg.Gpu = .{};
    try g.open(.{ .name = "zpm-dxg-q4" });
    defer g.close();
    const sm = nvidia.chips.smOfPci(g.ids.device);
    if (sm != .sm_120) return error.RequiresSm120;
    var ch: dxg.Channel = .{};
    try ch.open(&g, ring, .{ .name = "zpm-dxg-q4" });
    defer ch.close();
    var sys: dxg.DxgDevice = undefined;
    sys.init(&g, &ch, arena);
    var vram: dxg.VramDevice = undefined;
    vram.init(&g, &ch);
    const dev = gpu.nvidia_device.over(&adapter, sys.device(), sys.device(), gpu.nvidia_device.rtx5070(8 << 30));
    defer adapter.release();
    adapter.gpu_only = vram.device();

    try vocab.build(source, index.summary.tokenizer_tokens);
    try merges.build(source, index.summary.tokenizer_merges, &vocab);
    const stream_prompts = std.mem.eql(u8, prompt, "--stdin");
    const count = if (stream_prompts) 0 else try tokenizer.encodeChatTurn(source, &vocab, &merges, "", prompt, false, &tokens);
    if (generation == 0 or generation >= context or count > context - generation) return error.ContextCapacity;
    out("Loading direct Qwen3.5 GPU executor, {d} layers, context {d}\n", .{ index.summary.block_count, context });
    const load_start = nowNs();
    try executor.init(&.{.sm_120}, dev, &work, combined_source, &index, tokens.len, .{
        .aligned_q6 = aligned,
        .tiled_q4 = tiled,
        .tiled_q6 = tiled_all,
        .verification_enabled = mode == .check_verify or mode == .check_verify_full or use_mtp,
        .draft_enabled = use_mtp,
        .wide_mma_enabled = mode == .tune_imma_tiled or mode == .check_tiles_tiled,
        .lane_major_enabled = expanded or lane_weights or mode == .tune_mtp_lanes or mode == .check_tiles_tiled,
        .expanded_q4 = expanded,
        .q4_lane_weights = lane_weights,
        .schedule_tuning = scheduled,
        .exact_mma_enabled = exact_mma,
        .lane_approx_mma_enabled = lane_approx,
        .scaled_cache_budget = if (cached_mma) 1536 << 20 else 0,
        .gdn_vector_enabled = mode == .check_gdn_vector,
    });
    if (mode == .tune_mtp_short or mode == .tune_mtp_lanes or mode == .tune_mtp_expanded or lane_weights or mode == .run_mtp) executor.draft_vocab_limit = 65536;
    defer executor.deinit();
    out("Load {d:.3} seconds\n", .{@as(f64, @floatFromInt(nowNs() - load_start)) / 1e9});
    if (cached_mma) out("Scaled Q4 cache bytes={d}\n", .{executor.scaled_cache_bytes});
    switch (mode) {
        .check_gdn_vector => {
            if (stream_prompts) return error.FixedPromptRequired;
            if (count < 17) return error.PromptTooShort;
            executor.ragged_tiles = true;
            return checkSplitGdn(tokens[0..count]);
        },
        .check_cached_mma => {
            if (stream_prompts) return error.FixedPromptRequired;
            return checkCachedMma(tokens[0..count]);
        },
        .check_exact_mma => {
            if (stream_prompts) return error.FixedPromptRequired;
            return checkExactMma(tokens[0..count]);
        },
        .check_tiles, .check_tiles_aligned, .check_tiles_tiled, .check_lane_approx => {
            if (stream_prompts) return error.FixedPromptRequired;
            return checkProjectionTiles(tokens[0..count]);
        },
        .check_verify, .check_verify_full => {
            if (stream_prompts) return error.FixedPromptRequired;
            return checkVerifiedPairs(tokens[0..count], generation);
        },
        .check_decode, .check_decode_aligned, .check_decode_tiled, .check_decode_tiled_all, .check_decode_expanded, .check_decode_weight_lanes, .check_decode_scheduled => {
            if (stream_prompts) return error.FixedPromptRequired;
            return checkDecodeTuning(tokens[0..count], generation);
        },
        else => {},
    }
    var input: PromptInput = .{};
    var ids: [context]u32 = undefined;
    const end_token = vocab.lookup(source, "<|im_end|>");
    const eos_token = vocab.lookup(source, "<|endoftext|>");
    out("ready context={d} layers={d} layout={s}\n", .{ context, executor.plan.layer_count, if (expanded) "expanded-q4-compact-q6" else if (lane_weights) "lane-weights-q4-compact-q6" else if (tiled_all) "tiled-q4-q6" else if (tiled) "tiled-q4-compact-q6" else if (aligned) "compact-q6" else "raw" });
    for (0..repeats) |run_id| {
        const prompt_count = if (stream_prompts)
            try tokenizer.encodeChatTurn(source, &vocab, &merges, "", (try input.next()) orelse return error.IncompletePromptSet, false, &tokens)
        else
            count;
        if (prompt_count == 0 or prompt_count > context - generation) return error.ContextCapacity;
        if (run_id != 0) try executor.reset();
        executor.use_mma_q4 = exact_mma or lane_approx or mode == .tune_imma or mode == .tune_imma_tiled;
        executor.use_cached_mma = cached_mma;
        executor.use_mma_q6 = mode == .tune_imma or mode == .tune_imma_tiled or mode == .tune_mtp_approx_q6;
        if ((run_id == 0 and (mode == .run_fast or (use_mtp and stream_text))) or (run_id == 1 and (mode == .tune or mode == .tune_aligned or mode == .tune_tiled or mode == .tune_imma or mode == .tune_imma_tiled or mode == .tune_tiled_all or (use_mtp and !stream_text) or mode == .check_session))) {
            const tune_start = nowNs();
            for (try executor.tune()) |t| {
                out("Tune {s} rows={d} blocks={d} chosen={d} ns={any}\n", .{ @tagName(t.format), t.rows, t.blocks, t.chosen, t.ns });
            }
            for (try executor.tunePrefill(@intCast(prompt_count))) |t| {
                out("Tune prefill {s} rows={d} blocks={d} chosen={d} ns={any} imma_ns={d} wide_ns={d} dual_ns={d} imma_chosen={} wide={} dual={}\n", .{ @tagName(t.format), t.rows, t.blocks, t.prefill_chosen, t.prefill_ns, t.imma_ns, t.imma_wide_ns, t.imma_dual_ns, t.imma_chosen, t.imma_wide, t.imma_dual });
            }
            if (use_mtp) for (try executor.tunePair()) |t| {
                out("Tune pair {s} rows={d} blocks={d} chosen={d} reference_fallback={} ns={any}\n", .{ @tagName(t.format), t.rows, t.blocks, t.pair_chosen, t.pair_reference_fallback, t.pair_ns });
            };
            _ = try executor.tuneGreedyHead();
            out("Greedy head tuning selected={any} ns={any}\n", .{ executor.head_choice, executor.head_timings });
            out("calibration_ns={d}\n", .{nowNs() - tune_start});
        }
        const start = nowNs();
        var token = try executor.prefillGreedy(tokens[0..prompt_count]);
        const pref = nowNs();
        var produced: usize = 0;
        var decode_steps: usize = 0;
        if (use_mtp and generation > 2 and token != end_token and token != eos_token) {
            ids[0] = token;
            produced = 1;
            if (stream_text) try writeToken(source, token);
            var proposal = try executor.initDraft(tokens[0..prompt_count], token);
            var accepted: usize = 0;
            var proposed: usize = 0;
            while (produced < generation) {
                if (generation - produced == 1) {
                    token = try executor.greedy(token);
                    if (token != end_token and token != eos_token) {
                        ids[produced] = token;
                        produced += 1;
                        if (stream_text) try writeToken(source, token);
                    }
                    break;
                }
                const result = try executor.verifyPair(token, proposal);
                proposed += 1;
                if (result[0] == end_token or result[0] == eos_token) break;
                ids[produced] = result[0];
                produced += 1;
                token = result[0];
                if (stream_text) try writeToken(source, token);
                if (result[0] == proposal) {
                    accepted += 1;
                    if (result[1] == end_token or result[1] == eos_token) break;
                    ids[produced] = result[1];
                    produced += 1;
                    token = result[1];
                    if (stream_text) try writeToken(source, token);
                    if (produced + 1 < generation) proposal = try executor.draftNext(&result);
                } else if (produced + 1 < generation) {
                    proposal = try executor.draftNext(&.{token});
                }
            }
            decode_steps = produced - 1;
            out("MTP proposed={d} accepted={d} draft_limit={d}\n", .{ proposed, accepted, executor.draft_active_limit });
        } else {
            while (produced < generation and end_token != token and eos_token != token) {
                ids[produced] = token;
                produced += 1;
                if (stream_text) try writeToken(source, token);
                if (produced < generation) {
                    token = try executor.greedy(token);
                    decode_steps += 1;
                }
            }
        }
        const finished = nowNs();
        const pp = @as(f64, @floatFromInt(prompt_count)) * 1e9 / @as(f64, @floatFromInt(pref - start));
        const tg = if (decode_steps > 0) @as(f64, @floatFromInt(decode_steps)) * 1e9 / @as(f64, @floatFromInt(finished - pref)) else 0;
        const verify_approx = approximate_mtp and produced == generation;
        if (verify_approx) {
            // The experimental prefill uses a different floating-point
            // reduction order. Verify the real draft run against serial
            // target decoding from the exact same calibrated prefill.
            const verification_start = nowNs();
            const reference = try executor.step(ids[produced - 1], true);
            @memcpy(expected_logits[0..reference.len], reference);
            const logits_len = reference.len;
            try executor.reset();
            var serial = try executor.prefillGreedy(tokens[0..prompt_count]);
            for (ids[0..produced], 0..) |want, i| {
                if (serial != want) {
                    out("Serial token mismatch at output index {d}: speculative={d}, serial={d}\n", .{ i, want, serial });
                    return error.TokenMismatch;
                }
                if (i + 1 < produced) serial = try executor.greedy(serial);
            }
            const actual = try executor.step(ids[produced - 1], true);
            if (actual.len != logits_len or !std.mem.eql(u8, std.mem.sliceAsBytes(expected_logits[0..logits_len]), std.mem.sliceAsBytes(actual))) return error.LogitMismatch;
            out("Approximate prefill MTP verification: {d} serial-matching token IDs, {d} bit-identical final logits, verification_ns={d}\n", .{ produced, logits_len, nowNs() - verification_start });
        }
        if (stream_text) {
            _ = linux.write(1, "\n", 1);
        } else {
            for (ids[0..@min(produced, 6)]) |id| {
                var scratch: [512]u8 = undefined;
                var decoded: [512]u8 = undefined;
                const result = try tokenizer.decodeToken(source, &vocab, id, &scratch, &decoded);
                out("token {d}: {s}\n", .{ id, decoded[0..result.bytes_written] });
            }
        }
        const fingerprint = std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(ids[0..produced]));
        out("run {d} pp={d:.3} tg={d:.3} prompt={d} generated={d} decode_steps={d} pp_ns={d} tg_ns={d} ids={x}\n", .{ run_id, pp, tg, prompt_count, produced, decode_steps, pref - start, finished - pref, fingerprint });
        if (mode != .run_mtp_tensor and run_id + 1 == repeats and produced == generation) {
            if (!verify_approx and executor.position < tokens.len and executor.beginProfile()) {
                _ = try executor.greedy(ids[produced - 1]);
                for (executor.endProfile(), 0..) |entry, i| {
                    if (entry.dispatches == 0) continue;
                    const tag: native.Kernel = @fromBackingInt(@intCast(i));
                    out("profile {s} {d} dispatches {d:.3} ms\n", .{ @tagName(tag), entry.dispatches, @as(f64, @floatFromInt(entry.ns)) / 1e6 });
                }
            }
            try executor.reset();
            if (executor.beginProfile()) {
                _ = try executor.prefillGreedy(tokens[0..prompt_count]);
                for (executor.endProfile(), 0..) |entry, i| {
                    if (entry.dispatches == 0) continue;
                    const tag: native.Kernel = @fromBackingInt(@intCast(i));
                    out("prefill profile {s} {d} dispatches {d:.3} ms\n", .{ @tagName(tag), entry.dispatches, @as(f64, @floatFromInt(entry.ns)) / 1e6 });
                }
            }
        }
    }
}

fn writeToken(source: gguf.Source, token: u32) !void {
    var scratch: [512]u8 = undefined;
    var decoded: [512]u8 = undefined;
    const result = try tokenizer.decodeToken(source, &vocab, token, &scratch, &decoded);
    _ = linux.write(1, &decoded, result.bytes_written);
}

fn checkVerifiedPairs(prompt: []const u32, generation: usize) !void {
    if (generation < 3 or prompt.len + generation + 1 >= context) return error.ContextCapacity;
    var expected: [context]u32 = undefined;
    try executor.prefill(prompt[0 .. prompt.len - 1]);
    expected[0] = try executor.greedy(prompt[prompt.len - 1]);
    const serial_start = nowNs();
    for (1..generation) |i| expected[i] = try executor.greedy(expected[i - 1]);
    const serial_ns = nowNs() - serial_start;
    const reference = try executor.step(expected[generation - 1], true);
    @memcpy(expected_logits[0..reference.len], reference);
    const logits_len = reference.len;
    try executor.reset();
    if (try executor.prefillGreedy(prompt) != expected[0]) return error.LogitMismatch;
    const pair_start = nowNs();
    var cursor: usize = 0;
    var proposals: usize = 0;
    var accepted: usize = 0;
    while (cursor + 2 < generation) {
        const want = expected[cursor + 1];
        const proposal = if (proposals % 2 == 0) want else (want + 1) % executor.plan.vocabulary_size;
        const result = try executor.verifyPair(expected[cursor], proposal);
        proposals += 1;
        if (result[0] != want) return error.LogitMismatch;
        cursor += 1;
        if (result[0] == proposal) {
            accepted += 1;
            cursor += 1;
            if (result[1] != expected[cursor]) return error.LogitMismatch;
        }
    }
    if (cursor + 1 < generation and try executor.greedy(expected[cursor]) != expected[cursor + 1]) return error.LogitMismatch;
    const pair_ns = nowNs() - pair_start;
    const actual = try executor.step(expected[generation - 1], true);
    if (actual.len != logits_len or !std.mem.eql(u8, std.mem.sliceAsBytes(expected_logits[0..logits_len]), std.mem.sliceAsBytes(actual))) return error.LogitMismatch;
    out("Verified pair rollback: {d} proposals, {d} accepted, {d} rejected, {d} exact generated IDs, {d} bit-identical final logits\n", .{ proposals, accepted, proposals - accepted, generation, logits_len });
    const transitions = @as(f64, @floatFromInt(generation - 1));
    out("Oracle proposal diagnostic: serial {d:.3} tok/s, verification {d:.3} tok/s, fingerprint {x}\n", .{ transitions * 1e9 / @as(f64, @floatFromInt(serial_ns)), transitions * 1e9 / @as(f64, @floatFromInt(pair_ns)), std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(expected[0..generation])) });
}

// Run both projection implementations on the same initial state. The first
// four real layers include GDN and attention, and the original output head
// makes it possible to compare the whole vocabulary after the prompt tile.
fn checkCachedMma(prompt: []const u32) !void {
    if (prompt.len <= 8) return error.PromptTooShortForTiles;
    const program = executor.programs[@backingInt(native.Kernel.q4_imma_cached)] orelse return error.ExactMmaUnavailable;
    var tensors: usize = 0;
    for (executor.scaled_weights) |weight| if (weight.gpu != 0) { tensors += 1; };
    out("Cached exact Q4 IMMA tensors={d} registers={d} bytes={d}\n", .{ tensors, program.bin.regs, program.bin.code.len });
    executor.use_cached_mma = false;
    executor.ragged_tiles = true;
    try executor.prefill(prompt[0 .. prompt.len - 1]);
    const reference = try executor.step(prompt[prompt.len - 1], true);
    @memcpy(expected_logits[0..reference.len], reference);
    try executor.reset();
    executor.use_cached_mma = true;
    executor.check_mma = true;
    executor.prefill(prompt[0 .. prompt.len - 1]) catch |err| {
        const tensor_name = if (executor.check_tensor) |tensor_index| index.tensors[tensor_index].nameSlice() else "unknown tensor";
        out("Cached exact Q4 IMMA projection check failed in {s}: {s}\n", .{ tensor_name, @errorName(err) });
        return err;
    };
    const checked = try executor.step(prompt[prompt.len - 1], true);
    if (!std.mem.eql(u8, std.mem.sliceAsBytes(expected_logits[0..checked.len]), std.mem.sliceAsBytes(checked))) return error.LogitMismatch;
    out("Cached exact Q4 IMMA: each projection matched KIR bit for bit; full vocabulary fingerprint {x}\n", .{std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(checked))});
    executor.check_mma = false;
    var timings: [2][7]u64 = undefined;
    for (0..timings[0].len) |rep| {
        for (0..timings.len) |order| {
            const variant = (rep + order) % timings.len;
            try executor.reset();
            executor.use_cached_mma = variant == 1;
            const start = nowNs();
            try executor.prefill(prompt[0 .. prompt.len - 1]);
            timings[variant][rep] = nowNs() - start;
        }
    }
    for (&timings) |*values| std.mem.sort(u64, values, {}, comptime std.sort.asc(u64));
    out("Cached exact Q4 IMMA, 7 interleaved runs: KIR {d:.3} ms, cached Tensor Core {d:.3} ms\n", .{ @as(f64, @floatFromInt(timings[0][3])) / 1e6, @as(f64, @floatFromInt(timings[1][3])) / 1e6 });
}

fn checkExactMma(prompt: []const u32) !void {
    if (prompt.len <= 8) return error.PromptTooShortForTiles;
    const program = executor.programs[@backingInt(native.Kernel.q4_imma)] orelse return error.ExactMmaUnavailable;
    const shared_program = executor.programs[@backingInt(native.Kernel.q4_imma_wide)] orelse return error.ExactMmaUnavailable;
    const dual_program = executor.programs[@backingInt(native.Kernel.q4_imma_dual)] orelse return error.ExactMmaUnavailable;
    out("Exact Q4 IMMA registers={d} bytes={d}; shared registers={d} bytes={d} shared_bytes={d}; dual registers={d} bytes={d}\n", .{ program.bin.regs, program.bin.code.len, shared_program.bin.regs, shared_program.bin.code.len, shared_program.bin.shared_bytes, dual_program.bin.regs, dual_program.bin.code.len });
    executor.use_mma_q4 = false;
    executor.ragged_tiles = true;
    try executor.prefill(prompt[0 .. prompt.len - 1]);
    const reference = try executor.step(prompt[prompt.len - 1], true);
    @memcpy(expected_logits[0..reference.len], reference);
    for ([_][]const u8{ "separate", "shared", "dual" }, 0..) |layout, variant| {
        try executor.reset();
        executor.use_mma_q4 = true;
        executor.use_wide_mma = variant == 1;
        executor.use_dual_mma = variant == 2;
        executor.check_mma = true;
        executor.prefill(prompt[0 .. prompt.len - 1]) catch |err| {
            const tensor_name = if (executor.check_tensor) |tensor_index| index.tensors[tensor_index].nameSlice() else "paired projection";
            out("Exact Q4 IMMA {s} projection check failed in {s}: {s}\n", .{ layout, tensor_name, @errorName(err) });
            return err;
        };
        const checked = try executor.step(prompt[prompt.len - 1], true);
        if (!std.mem.eql(u8, std.mem.sliceAsBytes(expected_logits[0..checked.len]), std.mem.sliceAsBytes(checked))) return error.LogitMismatch;
        out("Exact Q4 IMMA {s}: each projection matched KIR bit for bit; full vocabulary fingerprint {x}\n", .{ layout, std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(checked)) });
    }
    executor.check_mma = false;
    var timings: [4][7]u64 = undefined;
    for (0..timings[0].len) |rep| {
        for (0..timings.len) |order| {
            const variant = (rep + order) % timings.len;
            try executor.reset();
            executor.use_mma_q4 = variant != 0;
            executor.use_wide_mma = variant == 2;
            executor.use_dual_mma = variant == 3;
            const start = nowNs();
            try executor.prefill(prompt[0 .. prompt.len - 1]);
            timings[variant][rep] = nowNs() - start;
        }
    }
    for (&timings) |*values| std.mem.sort(u64, values, {}, comptime std.sort.asc(u64));
    out("Exact Q4 IMMA, 7 interleaved runs: KIR {d:.3} ms, Tensor Core {d:.3} ms, shared weights {d:.3} ms, dual panels {d:.3} ms\n", .{ @as(f64, @floatFromInt(timings[0][3])) / 1e6, @as(f64, @floatFromInt(timings[1][3])) / 1e6, @as(f64, @floatFromInt(timings[2][3])) / 1e6, @as(f64, @floatFromInt(timings[3][3])) / 1e6 });
}

fn checkProjectionTiles(prompt: []const u32) !void {
    if (prompt.len <= 8) return error.PromptTooShortForTiles;
    executor.prefill_limit = 8;
    executor.ragged_tiles = false;
    executor.use_ffn_pair = false;
    executor.use_mma_q4 = false;
    executor.use_mma_q6 = false;
    executor.use_gdn_batch = false;
    executor.use_attention_batch = false;
    try executor.prefill(prompt[0 .. prompt.len - 1]);
    const reference = try executor.step(prompt[prompt.len - 1], true);
    if (reference.len > expected_logits.len) return error.VocabularyCapacity;
    out("Prefill logits fingerprint {x}, aligned Q6_K={}\n", .{ std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(reference)), executor.aligned_q6 });
    @memcpy(expected_logits[0..reference.len], reference);
    const cases = [_]struct { name: []const u8, q4: bool, q6: bool, batch_gdn: bool = false, batch_attention: bool = false, batch_limit: u32 = 8, ffn_pair: bool = false, gdn_coeff: bool = false, gdn_prepare: bool = false, ragged: bool = false }{
        .{ .name = "KIR repeat", .q4 = false, .q6 = false },
        .{ .name = "Q4 IMMA", .q4 = true, .q6 = false },
        .{ .name = "Q6 IMMA", .q4 = false, .q6 = true },
        .{ .name = "Q4 and Q6 IMMA", .q4 = true, .q6 = true },
        .{ .name = "KIR with batched GDN", .q4 = false, .q6 = false, .batch_gdn = true },
        .{ .name = "KIR with both batched mixers", .q4 = false, .q6 = false, .batch_gdn = true, .batch_attention = true },
        .{ .name = "KIR with 32-token tiles", .q4 = false, .q6 = false, .batch_gdn = true, .batch_attention = true, .batch_limit = native.max_batch },
        .{ .name = "KIR with paired FFN", .q4 = false, .q6 = false, .batch_gdn = true, .batch_attention = true, .batch_limit = native.max_batch, .ffn_pair = true },
        .{ .name = "KIR with paired batched GDN coefficients", .q4 = false, .q6 = false, .batch_gdn = true, .batch_attention = true, .batch_limit = native.max_batch, .ffn_pair = true, .gdn_coeff = true },
        .{ .name = "KIR with prepared GDN Q/K", .q4 = false, .q6 = false, .batch_gdn = true, .batch_attention = true, .batch_limit = native.max_batch, .ffn_pair = true, .gdn_prepare = true },
        .{ .name = "KIR with partial tile", .q4 = false, .q6 = false, .batch_gdn = true, .batch_attention = true, .batch_limit = native.max_batch, .ffn_pair = true, .ragged = true },
        .{ .name = "Q4 and Q6 IMMA ragged panels", .q4 = true, .q6 = true, .batch_gdn = true, .batch_attention = true, .batch_limit = native.max_batch, .ragged = true },
        .{ .name = "Q4 IMMA ragged panels", .q4 = true, .q6 = false, .batch_gdn = true, .batch_attention = true, .batch_limit = native.max_batch, .ragged = true },
        .{ .name = "KIR after IMMA", .q4 = false, .q6 = false },
    };
    var failed = false;
    for (cases) |item| {
        try executor.reset();
        executor.use_mma_q4 = item.q4;
        executor.use_mma_q6 = item.q6;
        executor.use_gdn_batch = item.batch_gdn;
        executor.use_attention_batch = item.batch_attention;
        executor.prefill_limit = item.batch_limit;
        executor.use_ffn_pair = item.ffn_pair;
        executor.use_coeff_batch = item.gdn_coeff;
        executor.use_gdn_prepare = item.gdn_prepare;
        executor.ragged_tiles = item.ragged;
        const start = nowNs();
        try executor.prefill(prompt[0 .. prompt.len - 1]);
        const prefill_ns = nowNs() - start;
        const actual = try executor.step(prompt[prompt.len - 1], true);
        var error_sq: f64 = 0;
        var reference_sq: f64 = 0;
        var ref_best: usize = 0;
        var actual_best: usize = 0;
        var changed: usize = 0;
        for (expected_logits[0..actual.len], actual, 0..) |want, got, i| {
            if (!std.math.isFinite(want) or !std.math.isFinite(got)) return error.NonFiniteLogits;
            const diff = @as(f64, got) - want;
            error_sq += diff * diff;
            reference_sq += @as(f64, want) * want;
            if (want != got) changed += 1;
            if (want > expected_logits[ref_best]) ref_best = i;
            if (got > actual[actual_best]) actual_best = i;
        }
        const error_l2 = @sqrt(error_sq / @max(reference_sq, 1e-30));
        out("{s}, {d} real layers, {d} tokens, {d} logits: relative L2 {e}, top IDs {d}/{d}, changed {d}, tiles {d:.3} ms\n", .{ item.name, executor.plan.layer_count, prompt.len, actual.len, error_l2, ref_best, actual_best, changed, @as(f64, @floatFromInt(prefill_ns)) / 1e6 });
        if (!item.q4 and !item.q6) failed = failed or error_l2 != 0 or ref_best != actual_best;
    }
    try executor.reset();
    executor.use_mma_q4 = true;
    executor.use_mma_q6 = true;
    executor.check_mma = true;
    executor.use_wide_mma = executor.tiled_q4;
    executor.prefill_limit = native.max_batch;
    executor.ragged_tiles = true;
    try executor.prefill(prompt[0 .. prompt.len - 1]);
    const check_name = if (executor.check_tensor) |ti_idx| index.tensors[ti_idx].nameSlice() else "none";
    out("IMMA/KIR with the same live device activations: peak relative L2 {e} in {s}\n", .{ executor.check_peak_l2, check_name });
    if (failed or executor.check_peak_l2 > 0.00002) return error.LogitMismatch;

    executor.check_mma = false;
    executor.use_wide_mma = false;
    executor.use_mma_q4 = false;
    executor.use_mma_q6 = false;
    executor.use_gdn_batch = true;
    executor.use_attention_batch = true;
    executor.prefill_limit = native.max_batch;
    executor.ffn_pair_min_batch = 1;
    for ([_]usize{ native.max_batch, 1 }) |limit| {
        executor.prefill_limit = @intCast(limit);
        const prompt_len = if (limit == 1) @min(prompt.len, 8) else prompt.len;
        var timings: [2][9]u64 = undefined;
        for (0..timings[0].len) |rep| {
            for (0..2) |order| {
                const variant = (rep + order) % 2;
                try executor.reset();
                executor.use_ffn_pair = variant == 1;
                const start = nowNs();
                try executor.prefill(prompt[0..prompt_len]);
                timings[variant][rep] = nowNs() - start;
            }
        }
        for (&timings) |*values| std.mem.sort(u64, values, {}, comptime std.sort.asc(u64));
        out("FFN paired trial, tile limit {d}, {d} tokens, median of nine alternating runs: separate {d:.3} ms, paired {d:.3} ms\n", .{ limit, prompt_len, @as(f64, @floatFromInt(timings[0][4])) / 1e6, @as(f64, @floatFromInt(timings[1][4])) / 1e6 });
    }
    if (prompt.len >= 16) {
        executor.prefill_limit = native.max_batch;
        executor.use_ffn_pair = true;
        var timings: [3][9]u64 = undefined;
        for (0..timings[0].len) |rep| {
            for (0..timings.len) |order| {
                const variant = (rep + order) % timings.len;
                try executor.reset();
                executor.use_coeff_batch = variant == 1;
                executor.use_gdn_prepare = variant == 2;
                const start = nowNs();
                try executor.prefill(prompt);
                timings[variant][rep] = nowNs() - start;
            }
        }
        for (&timings) |*values| std.mem.sort(u64, values, {}, comptime std.sort.asc(u64));
        out("Batched GDN trial, {d} tokens, nine interleaved runs: baseline {d:.3} ms, paired coefficients {d:.3} ms, prepared Q/K {d:.3} ms\n", .{ prompt.len, @as(f64, @floatFromInt(timings[0][4])) / 1e6, @as(f64, @floatFromInt(timings[1][4])) / 1e6, @as(f64, @floatFromInt(timings[2][4])) / 1e6 });
        executor.use_coeff_batch = false;
        for ([_]bool{ false, true }) |prepared| {
            try executor.reset();
            executor.use_gdn_prepare = prepared;
            if (!executor.beginProfile()) break;
            try executor.prefill(prompt);
            for (executor.endProfile(), 0..) |entry, i| {
                if (entry.dispatches == 0) continue;
                const tag: native.Kernel = @fromBackingInt(@intCast(i));
                out("Prefill profile prepared={} {s} {d} dispatches {d:.3} ms\n", .{ prepared, @tagName(tag), entry.dispatches, @as(f64, @floatFromInt(entry.ns)) / 1e6 });
            }
        }
    }
    executor.use_coeff_batch = false;
    executor.use_gdn_prepare = false;
    executor.prefill_limit = native.max_batch;
    executor.use_ffn_pair = true;
    var scheduling: [2][9]u64 = undefined;
    for (0..scheduling[0].len) |rep| {
        for (0..2) |order| {
            const variant = (rep + order) % 2;
            try executor.reset();
            executor.ragged_tiles = variant == 1;
            const start = nowNs();
            try executor.prefill(prompt[0 .. prompt.len - 1]);
            scheduling[variant][rep] = nowNs() - start;
        }
    }
    for (&scheduling) |*values| std.mem.sort(u64, values, {}, comptime std.sort.asc(u64));
    out("Partial tile trial, {d} tokens, nine interleaved runs: split {d:.3} ms, partial {d:.3} ms\n", .{ prompt.len - 1, @as(f64, @floatFromInt(scheduling[0][4])) / 1e6, @as(f64, @floatFromInt(scheduling[1][4])) / 1e6 });
    try checkPartialBoundaries(prompt);
    try checkSplitGdn(prompt);
    if (executor.tiled_q4) {
        try checkLaneMajorQ4(prompt);
        try checkWideMma(prompt);
    }
}

fn checkLaneMajorQ4(prompt: []const u32) !void {
    if (prompt.len < 17) return;
    executor.ragged_tiles = true;
    const variants: [3]native.Q4LaneMajorCheck = .{ .off, .direct, .shared };
    var timings: [variants.len][7]u64 = undefined;
    for (0..timings[0].len) |rep| {
        for (0..variants.len) |order| {
            const variant = (rep + order) % variants.len;
            try executor.reset();
            executor.q4_lane_major_check = variants[variant];
            const start = nowNs();
            try executor.prefill(prompt[0 .. prompt.len - 1]);
            timings[variant][rep] = nowNs() - start;
            if (rep == 0) {
                const logits = try executor.step(prompt[prompt.len - 1], true);
                if (variant == 0) @memcpy(expected_logits[0..logits.len], logits)
                else if (!std.mem.eql(u8, std.mem.sliceAsBytes(expected_logits[0..logits.len]), std.mem.sliceAsBytes(logits))) return error.LogitMismatch;
            }
        }
    }
    for (&timings) |*values| std.mem.sort(u64, values, {}, comptime std.sort.asc(u64));
    out("Q4 activation layout, 7 interleaved runs, bit-identical logits: original {d:.3} ms, direct lane-major {d:.3} ms, shared lane-major {d:.3} ms\n", .{ @as(f64, @floatFromInt(timings[0][3])) / 1e6, @as(f64, @floatFromInt(timings[1][3])) / 1e6, @as(f64, @floatFromInt(timings[2][3])) / 1e6 });
    executor.q4_lane_major_check = .off;
}

fn checkSplitGdn(prompt: []const u32) !void {
    if (prompt.len < 17) return;
    const variant_count: usize = if (executor.programs[@backingInt(native.Kernel.gdn_batch_vector)] == null) 2 else 3;
    var timings: [3][7]u64 = undefined;
    for (0..timings[0].len) |rep| {
        for (0..variant_count) |order| {
            const variant = (rep + order) % variant_count;
            try executor.reset();
            executor.use_gdn_split = variant == 1;
            executor.use_gdn_vector = variant == 2;
            const start = nowNs();
            try executor.prefill(prompt[0 .. prompt.len - 1]);
            timings[variant][rep] = nowNs() - start;
            if (rep == 0) {
                const logits = try executor.step(prompt[prompt.len - 1], true);
                if (variant == 0) @memcpy(expected_logits[0..logits.len], logits)
                else if (!std.mem.eql(u8, std.mem.sliceAsBytes(expected_logits[0..logits.len]), std.mem.sliceAsBytes(logits))) return error.LogitMismatch;
            }
        }
    }
    for (timings[0..variant_count]) |*values| std.mem.sort(u64, values, {}, comptime std.sort.asc(u64));
    out("GDN column split, 7 interleaved runs, bit-identical logits: shared head {d:.3} ms, split columns {d:.3} ms\n", .{ @as(f64, @floatFromInt(timings[0][3])) / 1e6, @as(f64, @floatFromInt(timings[1][3])) / 1e6 });
    if (variant_count == 3) out("GDN vector shared state, 7 interleaved runs, bit-identical logits: {d:.3} ms\n", .{@as(f64, @floatFromInt(timings[2][3])) / 1e6});
    executor.use_gdn_split = false;
    executor.use_gdn_vector = false;
}

fn checkWideMma(prompt: []const u32) !void {
    if (executor.programs[@backingInt(native.Kernel.q4_imma_wide)] == null) return error.WideMmaUnavailable;
    executor.use_mma_q4 = true;
    executor.ragged_tiles = true;
    var timings: [2][7]u64 = undefined;
    for (0..timings[0].len) |rep| {
        for (0..2) |order| {
            const variant = (rep + order) % 2;
            try executor.reset();
            executor.use_wide_mma = variant == 1;
            const start = nowNs();
            try executor.prefill(prompt[0 .. prompt.len - 1]);
            timings[variant][rep] = nowNs() - start;
            if (rep == 0) {
                const logits = try executor.step(prompt[prompt.len - 1], true);
                if (variant == 0) @memcpy(expected_logits[0..logits.len], logits)
                else if (!std.mem.eql(u8, std.mem.sliceAsBytes(expected_logits[0..logits.len]), std.mem.sliceAsBytes(logits))) return error.LogitMismatch;
            }
        }
    }
    for (&timings) |*values| std.mem.sort(u64, values, {}, comptime std.sort.asc(u64));
    out("Tiled Q4 IMMA, 7 interleaved runs, bit-identical logits: 8-token {d:.3} ms, 16-token {d:.3} ms\n", .{ @as(f64, @floatFromInt(timings[0][3])) / 1e6, @as(f64, @floatFromInt(timings[1][3])) / 1e6 });
    executor.use_mma_q4 = false;
    executor.use_wide_mma = false;
}

fn checkPartialBoundaries(prompt: []const u32) !void {
    var sample: [native.max_batch + 2]u32 = undefined;
    for (&sample, 0..) |*token, i| token.* = prompt[i % prompt.len];
    for ([_]usize{ 3, 5, 7, 9, 15, 17, 31, 32, 33, 63, 64, 65 }) |n| {
        try executor.reset();
        executor.ragged_tiles = false;
        try executor.prefill(sample[0..n]);
        const reference = try executor.step(sample[n], true);
        @memcpy(expected_logits[0..reference.len], reference);
        try executor.reset();
        executor.ragged_tiles = true;
        try executor.prefill(sample[0..n]);
        const actual = try executor.step(sample[n], true);
        if (!std.mem.eql(u8, std.mem.sliceAsBytes(expected_logits[0..actual.len]), std.mem.sliceAsBytes(actual))) {
            out("Partial tile parity failed after {d} tokens\n", .{n});
            return error.LogitMismatch;
        }
    }
    out("Partial tile boundaries: all logits bit-identical after 3–65 prefill tokens, across 12 lengths\n", .{});
}

fn checkDecodeTuning(prompt: []const u32, generation: usize) !void {
    if (generation < 2) return error.DecodeLength;
    for (executor.prefill_alternatives, 0..) |programs, fi| {
        for (programs, 0..) |maybe_program, li| {
            if (maybe_program) |program| out("Prefill program format={d} candidate={d} regs={d} shared={d} group={d} code_bytes={d}\n", .{ fi, li, program.bin.regs, program.bin.shared_bytes, program.bin.group[0], program.bin.code.len });
        }
    }
    executor.use_coeff_pair = false;
    try executor.prefill(prompt[0 .. prompt.len - 1]);
    const logits = try executor.step(prompt[prompt.len - 1], true);
    if (logits.len > expected_logits.len) return error.VocabularyCapacity;
    @memcpy(expected_logits[0..logits.len], logits);
    for (try executor.tune()) |t| {
        out("Tune {s} rows={d} blocks={d} chosen={d} ns={any}\n", .{ @tagName(t.format), t.rows, t.blocks, t.chosen, t.ns });
    }
    for (try executor.tunePrefill(@intCast(prompt.len - 1))) |t| {
        out("Tune prefill {s} rows={d} blocks={d} chosen={d} ns={any} imma_ns={d} imma_chosen={}\n", .{ @tagName(t.format), t.rows, t.blocks, t.prefill_chosen, t.prefill_ns, t.imma_ns, t.imma_chosen });
    }
    const fused_candidate = try executor.tuneGreedyHead();
    out("Greedy head timing selected={any} fastest_fused={any} ns={any}\n", .{ executor.head_choice, fused_candidate, executor.head_timings });
    const chosen = executor.head_choice;
    executor.head_choice = fused_candidate;
    try executor.reset();
    executor.use_coeff_pair = true;
    try executor.prefill(prompt[0 .. prompt.len - 1]);
    const tuned_logits = try executor.step(prompt[prompt.len - 1], true);
    if (!std.mem.eql(u8, std.mem.sliceAsBytes(expected_logits[0..tuned_logits.len]), std.mem.sliceAsBytes(tuned_logits))) return error.LogitMismatch;
    try checkSharedPrefill(prompt, tuned_logits.len);
    try checkSharedDecode(prompt, tuned_logits.len);

    var expected: [tokens.len]u32 = undefined;
    var timings: [4][7]u64 = undefined;
    var prefill_timings: [4][7]u64 = undefined;
    for (0..timings[0].len) |rep| {
        for (0..timings.len) |order| {
            const variant = (rep + order) % timings.len;
            executor.use_tuning = variant != 0;
            executor.use_prefill_tuning = variant != 0;
            executor.use_coeff_pair = variant == 2;
            executor.use_head_fusion = variant == 3;
            try executor.reset();
            const prefill_start = nowNs();
            try executor.prefill(prompt[0 .. prompt.len - 1]);
            var token = try executor.greedy(prompt[prompt.len - 1]);
            const start = nowNs();
            prefill_timings[variant][rep] = start - prefill_start;
            for (0..generation) |i| {
                if (rep == 0 and order == 0) expected[i] = token else if (expected[i] != token) return error.TokenMismatch;
                if (i + 1 < generation) token = try executor.greedy(token);
            }
            timings[variant][rep] = nowNs() - start;
        }
    }
    for (&timings) |*values| std.mem.sort(u64, values, {}, comptime std.sort.asc(u64));
    for (&prefill_timings) |*values| std.mem.sort(u64, values, {}, comptime std.sort.asc(u64));
    const generated: f64 = @floatFromInt(generation - 1);
    out("Decode logits fingerprint {x}, generated IDs fingerprint {x}, aligned Q6_K={}\n", .{ std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(expected_logits[0..tuned_logits.len])), std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(expected[0..generation])), executor.aligned_q6 });
    out("Decode tuning, {d} real layers, original head, {d} bit-identical logits and {d} matching token IDs: default {d:.3} tok/s, tuned {d:.3} tok/s, tuned with paired GDN coefficients {d:.3} tok/s (seven interleaved runs)\n", .{ executor.plan.layer_count, tuned_logits.len, generation, generated * 1e9 / @as(f64, @floatFromInt(timings[0][3])), generated * 1e9 / @as(f64, @floatFromInt(timings[1][3])), generated * 1e9 / @as(f64, @floatFromInt(timings[2][3])) });
    out("Prefill tuning, {d} tokens including first greedy selection: default {d:.3} ms, tuned {d:.3} ms (seven interleaved runs)\n", .{ prompt.len, @as(f64, @floatFromInt(prefill_timings[0][3])) / 1e6, @as(f64, @floatFromInt(prefill_timings[1][3])) / 1e6 });
    out("Fused greedy head trial: tuned {d:.3} tok/s, fused {d:.3} tok/s, {d} matching token IDs (seven interleaved runs)\n", .{ generated * 1e9 / @as(f64, @floatFromInt(timings[1][3])), generated * 1e9 / @as(f64, @floatFromInt(timings[3][3])), generation });
    executor.head_choice = chosen;
    executor.use_head_fusion = true;
}

fn checkSharedPrefill(prompt: []const u32, logits_count: usize) !void {
    var selected: [64]usize = undefined;
    const tuning = executor.tuned[0..executor.tuned_count];
    for (tuning, 0..) |entry, i| selected[i] = entry.prefill_chosen;
    defer for (tuning, 0..) |*entry, i| { entry.prefill_chosen = selected[i]; };
    if (tuning.len == 0) return;
    for (native.shared_prefill_first..tuning[0].prefill_ns.len) |candidate| {
        var shapes: usize = 0;
        for (tuning) |*entry| {
            entry.prefill_chosen = if (entry.prefill_ns[candidate] != 0) candidate else 0;
            if (entry.prefill_chosen != 0) shapes += 1;
        }
        if (shapes == 0) continue;
        try executor.reset();
        try executor.prefill(prompt[0 .. prompt.len - 1]);
        const actual = try executor.step(prompt[prompt.len - 1], true);
        if (logits_count != actual.len or !std.mem.eql(u8, std.mem.sliceAsBytes(expected_logits[0..logits_count]), std.mem.sliceAsBytes(actual))) {
            out("Shared panel {d} differs from raw logits\n", .{candidate});
            return error.LogitMismatch;
        }
        out("Shared panel {d}: {d} tuned shapes, {d} bit-identical logits\n", .{ candidate, shapes, logits_count });
    }
}

fn checkSharedDecode(prompt: []const u32, logits_count: usize) !void {
    var selected: [64]usize = undefined;
    const tuning = executor.tuned[0..executor.tuned_count];
    for (tuning, 0..) |entry, i| selected[i] = entry.chosen;
    defer for (tuning, 0..) |*entry, i| { entry.chosen = selected[i]; };
    if (tuning.len == 0) return;
    for (native.shared_decode_first..tuning[0].ns.len) |candidate| {
        var shapes: usize = 0;
        for (tuning) |*entry| {
            entry.chosen = if (entry.ns[candidate] != 0) candidate else 0;
            if (entry.chosen != 0) shapes += 1;
        }
        if (shapes == 0) continue;
        try executor.reset();
        try executor.prefill(prompt[0 .. prompt.len - 1]);
        const actual = try executor.step(prompt[prompt.len - 1], true);
        if (logits_count != actual.len or !std.mem.eql(u8, std.mem.sliceAsBytes(expected_logits[0..logits_count]), std.mem.sliceAsBytes(actual))) {
            out("Shared decode {d} differs from raw logits\n", .{candidate});
            return error.LogitMismatch;
        }
        out("Shared decode {d}: {d} tuned shapes, {d} bit-identical logits\n", .{ candidate, shapes, logits_count });
    }
}

pub fn main(init: std.process.Init) void {
    const argv = init.minimal.args.vector;
    if (argv.len < 4 or argv.len > 7) {
        out("usage: sbai-native <model.gguf> <prompt | --stdin> <generated tokens> [repeats] [--fast | --mtp | --mtp-tensor | --tune | --tune-aligned | --tune-tiled | --tune-imma | --tune-imma-tiled | --tune-tiled-all | --tune-mtp | --tune-mtp-short | --check-tiles | --check-tiles-tiled | --check-decode | --check-tiles-aligned | --check-decode-aligned | --check-decode-tiled | --check-decode-tiled-all | --check-gdn-vector | --check-verify | --check-verify-full | --check-session] [mtp-donor.gguf]\n", .{});
        linux.exit(2);
    }
    const generation = std.fmt.parseInt(usize, std.mem.span(argv[3]), 10) catch {
        linux.exit(2);
    };
    const repeats = if (argv.len >= 5) std.fmt.parseInt(usize, std.mem.span(argv[4]), 10) catch {
        linux.exit(2);
    } else 1;
    const flag = if (argv.len >= 6) std.mem.span(argv[5]) else "";
    const mode: Mode = if (std.mem.eql(u8, flag, "--check-gdn-vector")) .check_gdn_vector else if (std.mem.eql(u8, flag, "--check-lane-approx")) .check_lane_approx else if (std.mem.eql(u8, flag, "--tune-mtp-approx")) .tune_mtp_approx else if (std.mem.eql(u8, flag, "--tune-mtp-approx-q6")) .tune_mtp_approx_q6 else if (std.mem.eql(u8, flag, "--check-cached-mma")) .check_cached_mma else if (std.mem.eql(u8, flag, "--tune-mtp-cached")) .tune_mtp_cached else if (std.mem.eql(u8, flag, "--check-exact-mma")) .check_exact_mma else if (std.mem.eql(u8, flag, "--tune-mtp-exact-mma")) .tune_mtp_exact_mma else if (std.mem.eql(u8, flag, "--check-decode-scheduled")) .check_decode_scheduled else if (std.mem.eql(u8, flag, "--tune-mtp-scheduled")) .tune_mtp_scheduled else if (std.mem.eql(u8, flag, "--check-decode-weight-lanes")) .check_decode_weight_lanes else if (std.mem.eql(u8, flag, "--tune-mtp-weight-lanes")) .tune_mtp_weight_lanes else if (std.mem.eql(u8, flag, "--check-decode-expanded")) .check_decode_expanded else if (std.mem.eql(u8, flag, "--tune-mtp-expanded")) .tune_mtp_expanded else if (std.mem.eql(u8, flag, "--tune-mtp-lanes")) .tune_mtp_lanes else if (flag.len == 0) .run else if (std.mem.eql(u8, flag, "--fast")) .run_fast else if (std.mem.eql(u8, flag, "--mtp")) .run_mtp else if (std.mem.eql(u8, flag, "--mtp-tensor")) .run_mtp_tensor else if (std.mem.eql(u8, flag, "--tune")) .tune else if (std.mem.eql(u8, flag, "--tune-aligned")) .tune_aligned else if (std.mem.eql(u8, flag, "--tune-mtp-short")) .tune_mtp_short else if (std.mem.eql(u8, flag, "--tune-mtp")) .tune_mtp else if (std.mem.eql(u8, flag, "--tune-tiled-all")) .tune_tiled_all else if (std.mem.eql(u8, flag, "--check-decode-tiled-all")) .check_decode_tiled_all else if (std.mem.eql(u8, flag, "--tune-imma-tiled")) .tune_imma_tiled else if (std.mem.eql(u8, flag, "--check-tiles-tiled")) .check_tiles_tiled else if (std.mem.eql(u8, flag, "--tune-imma")) .tune_imma else if (std.mem.eql(u8, flag, "--tune-tiled")) .tune_tiled else if (std.mem.eql(u8, flag, "--check-decode-tiled")) .check_decode_tiled else if (std.mem.eql(u8, flag, "--check-tiles")) .check_tiles else if (std.mem.eql(u8, flag, "--check-decode")) .check_decode else if (std.mem.eql(u8, flag, "--check-tiles-aligned")) .check_tiles_aligned else if (std.mem.eql(u8, flag, "--check-decode-aligned")) .check_decode_aligned else if (std.mem.eql(u8, flag, "--check-verify-full")) .check_verify_full else if (std.mem.eql(u8, flag, "--check-verify")) .check_verify else if (std.mem.eql(u8, flag, "--check-session")) .check_session else linux.exit(2);
    report_fd = if (streamsTokens(mode)) 2 else 1;
    if (repeats == 0 or usesMtp(mode) != (argv.len == 7)) linux.exit(2);
    run(argv[1], std.mem.span(argv[2]), generation, repeats, mode, if (argv.len == 7) argv[6] else null) catch |err| {
        out("dxg_qwen35: {s} (DXG call {x}, status {d})\n", .{ @errorName(err), dxg.kmt.last_nr, dxg.kmt.last_status });
        linux.exit(1);
    };
}
