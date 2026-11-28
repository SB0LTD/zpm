//! @zpm/lfm3-gpu — LFM3's forward pass on an Adreno a7xx, in pure Sig.
//!
//! The same work as lfm3_executor.forwardInput, as one command stream per
//! call: per layer the pre-mixer RMSNorm and Q8_K quantization, the short
//! convolution or attention mixer, the residual (with LFM3's sandwich
//! norms), the SwiGLU FFN; then the output norm and the logits. Kernels are
//! lfm3_gpu_kernels'; the GPU is a zpm adreno Device (Galaxy's driver, or
//! the emulator in tests).
//!
//! Memory is the caller's device's, allocated once by `init` (no allocator
//! in sight afterwards): the model file, activations for `max_batch`
//! tokens, kernel code and the command stream. Each sequence's state is a
//! `Cache` the host makes with newCache (one per slot): the f16 KV cache and
//! the conv state in lfm3_executor's layout, in device memory the CPU maps
//! too, with the executor's view of it (`Cache.cpu`). With `source()` (the
//! model file in the GPU's memory) a host runs the CPU executor on the very
//! same state when the GPU fails (toCpu first), or for a call the GPU does
//! not take (error.LongContext).
//!
//! Between calls the conv state is the CPU's (a host keeps checkpoints of
//! it, as galaxy-think does): each call hands it to the GPU and fetches it
//! back. The KV cache is the GPU's until toCpu hands it over.

const std = @import("std");
const gguf = @import("gguf");
const lfm3 = @import("lfm3_plan");
const executor = @import("lfm3_executor");
const quantized = @import("quantized_linear");
const adreno = @import("adreno");
const kernels = @import("lfm3_gpu_kernels");

const ir3 = adreno.ir3;
const ir3_asm = adreno.ir3_asm;
const a7xx = adreno.a7xx;
const Device = adreno.device.Device;
const Buffer = adreno.device.Buffer;

pub const Error = error{
    /// The model's shapes are outside what the kernels do (head size 128,
    /// widths in 256-lane blocks, matrices of Q4_K/Q6_K rows in eights...).
    Unsupported,
    BatchCapacity,
    ContextCapacity,
    InvalidToken,
    StreamFull,
    /// The GPU did not finish the call (it hung or faulted): the cache is
    /// as it was before it, and the host runs the call on the CPU (toCpu
    /// first).
    DeviceLost,
    /// The call's attention would reach further back than the GPU's
    /// kernel does (kernels.MAX_ATTENTION_SPAN positions): the host runs it
    /// on the CPU (toCpu first).
    LongContext,
} || adreno.device.Error || ir3_asm.Error || a7xx.Error || executor.Error;

pub const Options = struct {
    max_batch: u32 = 64,
    /// How long one call may take on the GPU before it counts as slow (it
    /// is waited for still: see `finish`).
    timeout_us: u64 = 10_000_000,
    /// Diagnose mode, for a GPU the kernels have not run on before: each
    /// kernel dispatch of a forward is a submission of its own, waited for
    /// before the next, and `diagnose` is called with what it is (the
    /// layer, the kernel, the tensor, the tokens, the grid) just before it
    /// is submitted. The last line before a fault or a hang names the
    /// culprit; a dispatch that failed, or ran past diagnose_timeout_us,
    /// gets a line of its own. Slow (a submission and a wait per kernel),
    /// so null (one submission per call) unless looking for one.
    diagnose: ?*const fn (what: []const u8) void = null,
    diagnose_timeout_us: u64 = 2_000_000,
};

const MATRIX_VARIANTS = kernels.MAX_TOKENS;
/// The most positions an attention layer reads on the GPU (a call reaching
/// further back is error.LongContext: the CPU's).
pub const MAX_ATTENTION_SPAN = kernels.MAX_ATTENTION_SPAN;

/// The assembled kernels and where their code lives.
const Kernels = struct {
    q4k: [MATRIX_VARIANTS]ir3_asm.Kernel = undefined,
    q6k: [MATRIX_VARIANTS]ir3_asm.Kernel = undefined,
    q4k_va: [MATRIX_VARIANTS]u64 = undefined,
    q6k_va: [MATRIX_VARIANTS]u64 = undefined,
    norm_quant: ir3_asm.Kernel = undefined,
    norm_quant_va: u64 = 0,
    quant: ir3_asm.Kernel = undefined,
    quant_va: u64 = 0,
    residual: ir3_asm.Kernel = undefined,
    residual_va: u64 = 0,
    swiglu: ir3_asm.Kernel = undefined,
    swiglu_va: u64 = 0,
    conv: ir3_asm.Kernel = undefined,
    conv_va: u64 = 0,
    prepare: ir3_asm.Kernel = undefined,
    prepare_va: u64 = 0,
    attention: ir3_asm.Kernel = undefined,
    attention_va: u64 = 0,
};

/// Activation buffers (GPU address and CPU view), sized for max_batch.
const Scratch = struct {
    hidden: Buffer = .{},
    normalized: Buffer = .{},
    mixed: Buffer = .{},
    query: Buffer = .{},
    key: Buffer = .{},
    value: Buffer = .{},
    gate: Buffer = .{},
    mixer: Buffer = .{},
    projected: Buffer = .{},
    ffn_gate: Buffer = .{},
    ffn_up: Buffer = .{},
    act_q: Buffer = .{},
    act_d: Buffer = .{},
    act_sums: Buffer = .{},
    logits: Buffer = .{},
    rope_full: Buffer = .{},
    rope_swa: Buffer = .{},
};

/// A sequence's state on the GPU: the KV cache and conv state in
/// lfm3_executor's layout, in device memory the CPU maps too. `cpu` is the
/// executor's view of it (its slices are kv's and conv's CPU views).
pub const Cache = struct {
    cpu: executor.Cache,
    kv: Buffer,
    conv: Buffer,
    /// The CPU holds the KV rows (toCpu): they go to the GPU before its next
    /// call on this cache.
    kv_on_cpu: bool = false,
};

pub fn Backend(comptime tensor_capacity: usize) type {
    return struct {
        const Self = @This();

        dev: Device,
        options: Options,
        plan: *const lfm3.Plan,
        index: *const gguf.Index(tensor_capacity),
        model: Buffer,
        model_size: u64,
        /// The conv state as a call found it (the CPU's only): put back when
        /// the call fails, the GPU having written part of it.
        conv_snapshot: Buffer,
        s: Scratch = .{},
        k: Kernels = .{},
        code: Buffer,
        ib: Buffer,
        /// GPU calls that did not finish (each one fell back to the CPU), and
        /// why the last one did not.
        lost: u32 = 0,
        last_failure: ?adreno.device.Error = null,
        /// Calls that took longer than options.timeout_us (and finished).
        slow: u32 = 0,
        /// Diagnose mode: the layer being encoded (null: the output), the
        /// dispatches the last call submitted, and why the one that failed
        /// did.
        at_layer: ?u32 = null,
        call_tokens: u32 = 0,
        dispatches: u32 = 0,
        diag_failure: ?adreno.device.Error = null,

        /// Check the model, allocate everything, copy the model file in,
        /// assemble the kernels. `work` is the assembler's working storage.
        pub fn init(dev: Device, plan: *const lfm3.Plan, index: *const gguf.Index(tensor_capacity), file: gguf.Source, options: Options, work: *ir3_asm.Work) Error!Self {
            try supported(plan, index, options);
            var self = Self{
                .dev = dev,
                .options = options,
                .plan = plan,
                .index = index,
                .model = try dev.alloc(@intCast(file.size)),
                .model_size = file.size,
                .conv_snapshot = try dev.alloc(@max(try executor.requiredConvElements(plan), 1) * 4),
                .code = try dev.alloc(256 * 1024),
                .ib = try dev.alloc(1 << 20),
            };
            // The model file, as the GPU (and the CPU fallback) reads it.
            var at: u64 = 0;
            while (at < file.size) {
                const n: usize = @intCast(@min(file.size - at, 4 << 20));
                if (!file.read(at, self.model.cpu[@intCast(at)..][0..n])) return error.StorageNotMapped;
                at += n;
            }
            dev.toDevice(self.model, 0, @intCast(file.size));
            try self.allocScratch();
            try self.assemble(work);
            return self;
        }

        fn allocScratch(self: *Self) Error!void {
            const b: usize = self.options.max_batch;
            const h: usize = self.plan.hidden_size;
            const ff: usize = self.plan.feed_forward_size;
            const q: usize = self.plan.queryWidth();
            const kvw: usize = @as(usize, self.plan.max_kv_head_count) * self.plan.head_size;
            const widest = @max(@max(h, q), ff);
            const d = self.dev;
            self.s.hidden = try d.alloc(b * h * 4);
            self.s.normalized = try d.alloc(b * h * 4);
            self.s.mixed = try d.alloc(b * 3 * h * 4);
            self.s.query = try d.alloc(b * q * 4);
            self.s.key = try d.alloc(b * @max(kvw, 1) * 4);
            self.s.value = try d.alloc(b * @max(kvw, 1) * 4);
            self.s.gate = try d.alloc(b * @as(usize, self.plan.head_count) * 4);
            self.s.mixer = try d.alloc(b * @max(q, h) * 4);
            self.s.projected = try d.alloc(b * h * 4);
            self.s.ffn_gate = try d.alloc(b * ff * 4);
            self.s.ffn_up = try d.alloc(b * ff * 4);
            self.s.act_q = try d.alloc(b * widest);
            self.s.act_d = try d.alloc(b * widest / kernels.QK_K * 4);
            self.s.act_sums = try d.alloc(b * widest / 16 * 2);
            self.s.logits = try d.alloc(@as(usize, self.plan.vocabulary_size) * 4);
            const rope_bytes = b * @as(usize, self.plan.head_size / 2) * 2 * 4;
            self.s.rope_full = try d.alloc(rope_bytes);
            self.s.rope_swa = try d.alloc(rope_bytes);
        }

        fn assemble(self: *Self, work: *ir3_asm.Work) Error!void {
            const code: []u64 = @alignCast(std.mem.bytesAsSlice(u64, self.code.cpu));
            var used: usize = 0;
            const put = struct {
                fn f(c: []u64, u: *usize, w: *ir3_asm.Work, src: []const u8, va_base: u64, out_va: *u64) Error!ir3_asm.Kernel {
                    // (code starts on 128-byte boundaries: SP_CS_BASE)
                    u.* = std.mem.alignForward(usize, u.*, 16);
                    const k = try ir3_asm.assemble(ir3.A7XX, src, w, c[u.*..]);
                    out_va.* = va_base + u.* * 8;
                    u.* += k.code.len;
                    return k;
                }
            }.f;
            const va = self.code.va;
            inline for (0..MATRIX_VARIANTS) |t| {
                self.k.q4k[t] = try put(code, &used, work, comptime kernels.q4kMatrixSource(t + 1), va, &self.k.q4k_va[t]);
                self.k.q6k[t] = try put(code, &used, work, comptime kernels.q6kMatrixSource(t + 1), va, &self.k.q6k_va[t]);
            }
            // (widths up to 4096: one wave per 256-lane block, 16 at most)
            const waves = self.plan.hidden_size / kernels.QK_K;
            self.k.norm_quant = try put(code, &used, work, normQuantSource(waves), va, &self.k.norm_quant_va);
            self.k.residual = try put(code, &used, work, residualSource(waves, self.plan.sandwich_norms), va, &self.k.residual_va);
            self.k.quant = try put(code, &used, work, comptime kernels.quantSource(false, 1), va, &self.k.quant_va);
            self.k.swiglu = try put(code, &used, work, comptime kernels.swigluSource(), va, &self.k.swiglu_va);
            self.k.conv = try put(code, &used, work, convSourceFor(self.plan.conv_kernel), va, &self.k.conv_va);
            self.k.prepare = try put(code, &used, work, comptime kernels.prepareSource(), va, &self.k.prepare_va);
            self.k.attention = try put(code, &used, work, comptime kernels.attentionSource(), va, &self.k.attention_va);
            self.dev.toDevice(self.code, 0, used * 8);
        }

        /// The model file in GPU memory, for the CPU executor (fallback, and
        /// the parts that stay on the CPU).
        pub fn source(self: *const Self) gguf.Source {
            return .{ .context = self, .size = self.model_size, .read_at = readAt, .map_at = mapAt };
        }

        fn readAt(context: *const anyopaque, offset: u64, destination: []u8) bool {
            const self: *const Self = @ptrCast(@alignCast(context));
            if (offset > self.model_size or destination.len > self.model_size - offset) return false;
            @memcpy(destination, self.model.cpu[@intCast(offset)..][0..destination.len]);
            return true;
        }

        fn mapAt(context: *const anyopaque, offset: u64, length: usize, alignment: usize) ?[*]const u8 {
            const self: *const Self = @ptrCast(@alignCast(context));
            if (offset > self.model_size or length > self.model_size - offset) return null;
            const p = self.model.cpu[@intCast(offset)..].ptr;
            if (@intFromPtr(p) % alignment != 0) return null;
            return p;
        }

        /// A sequence's state for `context` positions, zeroed (position 0).
        pub fn newCache(self: *Self, context: u32) Error!Cache {
            const kv_n = try executor.requiredKvElements(self.plan, context);
            const conv_n = try executor.requiredConvElements(self.plan);
            const kv = try self.dev.alloc(kv_n * 2);
            errdefer self.dev.free(kv);
            const conv = try self.dev.alloc(@max(conv_n, 1) * 4);
            @memset(kv.cpu, 0);
            @memset(conv.cpu, 0);
            self.dev.toDevice(kv, 0, kv.cpu.len);
            self.dev.toDevice(conv, 0, conv.cpu.len);
            const kv_view: []u16 = @alignCast(std.mem.bytesAsSlice(u16, kv.cpu));
            const conv_view: []f32 = @alignCast(std.mem.bytesAsSlice(f32, conv.cpu));
            return .{ .cpu = .{ .kv = kv_view[0..kv_n], .conv = conv_view[0..conv_n], .context = context }, .kv = kv, .conv = conv };
        }

        pub fn freeCache(self: *Self, c: *Cache) void {
            self.dev.free(c.kv);
            self.dev.free(c.conv);
            c.* = undefined;
        }

        /// Hand the cache to the CPU: call before running the CPU executor on
        /// c.cpu. The next GPU call on it takes the KV rows back.
        pub fn toCpu(self: *Self, c: *Cache) void {
            self.dev.fromDevice(c.kv, 0, c.kv.cpu.len);
            c.kv_on_cpu = true;
        }

        /// After the last call with Output.hidden or .logits: the output-normed
        /// hidden state of its last position.
        pub fn hidden(self: *const Self) []const f32 {
            const v: []const f32 = @alignCast(std.mem.bytesAsSlice(f32, self.s.normalized.cpu));
            return v[0..self.plan.hidden_size];
        }

        /// After a call with Output.logits: the scores of its last position.
        pub fn logits(self: *const Self) []const f32 {
            const v: []const f32 = @alignCast(std.mem.bytesAsSlice(f32, self.s.logits.cpu));
            return v[0..self.plan.vocabulary_size];
        }

        /// Run `input` at the cache's next positions (as the CPU's
        /// forwardInput) and advance it. With Output.logits, the greedy
        /// token. error.DeviceLost or error.LongContext: the cache is as it
        /// was, and toCpu() + the CPU executor can do the call.
        pub fn forward(self: *Self, c: *Cache, input: executor.Input, output: executor.Output) Error!?u32 {
            const cache = &c.cpu;
            const plan = self.plan;
            const h: usize = plan.hidden_size;
            const count: usize = switch (input) {
                .tokens => |t| t.len,
                .embeddings => |e| e.len / h,
            };
            if (count == 0 or count > self.options.max_batch) return error.BatchCapacity;
            if (cache.position + count > cache.context) return error.ContextCapacity;
            if (self.span(cache.position + count) > kernels.MAX_ATTENTION_SPAN) return error.LongContext;
            // KV rows from a CPU fallback, and the CPU's conv state, to the GPU;
            // the conv state kept so a failed call can be undone.
            if (c.kv_on_cpu) {
                self.dev.toDevice(c.kv, 0, c.kv.cpu.len);
                c.kv_on_cpu = false;
            }
            const conv_bytes = cache.conv.len * 4;
            self.dev.toDevice(c.conv, 0, conv_bytes);
            @memcpy(self.conv_snapshot.cpu[0..conv_bytes], c.conv.cpu[0..conv_bytes]);
            // Inputs: token rows dequantized here (one row each), or given rows.
            const hid: []f32 = @alignCast(std.mem.bytesAsSlice(f32, self.s.hidden.cpu));
            switch (input) {
                .tokens => |tokens| {
                    const emb = try self.matrixInfo(plan.token_embedding);
                    for (tokens, 0..) |token, slot| {
                        if (token >= plan.vocabulary_size) return error.InvalidToken;
                        const row = self.model.cpu[@intCast(emb.offset + @as(u64, token) * emb.row_bytes)..][0..emb.row_bytes];
                        const dst = hid[slot * h ..][0..h];
                        if (emb.q4) try quantized.dequantizeQ4K(dst, row) else try quantized.dequantizeQ6K(dst, row);
                    }
                },
                .embeddings => |rows| @memcpy(hid[0..rows.len], rows),
            }
            self.dev.toDevice(self.s.hidden, 0, count * h * 4);
            // RoPE: full layers by rope_frequency_base and the factors, sliding
            // ones by their own base.
            const half: usize = plan.head_size / 2;
            const factors: ?[]const f32 = if (plan.rope_factors.present()) try self.vector(plan.rope_factors, half) else null;
            kernels.ropeTable(@alignCast(std.mem.bytesAsSlice(f32, self.s.rope_full.cpu)), cache.position, count, plan.head_size, plan.rope_frequency_base, factors);
            kernels.ropeTable(@alignCast(std.mem.bytesAsSlice(f32, self.s.rope_swa.cpu)), cache.position, count, plan.head_size, plan.rope_frequency_base_swa, null);
            self.dev.toDevice(self.s.rope_full, 0, count * half * 8);
            self.dev.toDevice(self.s.rope_swa, 0, count * half * 8);

            var st = a7xx.Stream{ .buf = self.ib.words() };
            self.dispatches = 0;
            self.call_tokens = @intCast(count);
            if (self.options.diagnose) |log| {
                // a submission per dispatch (launchAlone), each waited for
                self.diag_failure = null;
                self.encode(&st, c, count, output) catch |e| {
                    if (e == error.DeviceLost) return self.failed(c, self.diag_failure orelse error.DeviceLost);
                    return e;
                };
                var line: [128]u8 = undefined;
                log(std.fmt.bufPrint(&line, "lfm3-gpu: forward of {d} tokens at position {d}: all {d} dispatches done", .{ count, cache.position, self.dispatches }) catch "lfm3-gpu: forward done");
            } else {
                st.computeSetup();
                try self.encode(&st, c, count, output);
                st.cleanCaches();
                st.waitForIdle();
                st.check() catch return error.StreamFull;
                self.dev.toDevice(self.ib, 0, st.len * 4);
                const fence = self.dev.submit(self.ib, @intCast(st.len)) catch |e| return self.failed(c, e);
                self.finish(fence) catch |e| return self.failed(c, e);
            }
            self.dev.fromDevice(c.conv, 0, conv_bytes);
            cache.position += count;
            if (output == .none) return null;
            self.dev.fromDevice(self.s.normalized, 0, h * 4);
            if (output == .hidden) return null;
            self.dev.fromDevice(self.s.logits, 0, self.s.logits.cpu.len);
            return @intCast(argmax(self.logits()));
        }

        /// The call's kernels: every layer, then the output's norm and logits.
        fn encode(self: *Self, st: *a7xx.Stream, c: *const Cache, count: usize, output: executor.Output) Error!void {
            const plan = self.plan;
            const h: usize = plan.hidden_size;
            for (plan.layers[0..plan.layer_count], 0..) |*l, li| {
                self.at_layer = @intCast(li);
                try self.layer(st, l, c, count);
            }
            self.at_layer = null;
            if (output != .none) {
                // the last position's output norm (and its quantization)
                try self.normQuant(st, self.s.hidden.va + (count - 1) * h * 4, plan.output_norm, 1);
                if (output == .logits) try self.linear(st, plan.output, 1, self.s.logits.va);
            }
        }

        /// What a dispatch is, for diagnose mode's lines.
        const What = struct {
            kernel: []const u8,
            tensor: ?lfm3.TensorRef = null,
            first: u32 = 0,
            tokens: u32 = 0,
        };

        /// One kernel's launch: its program, its constants (c0.., and c6..
        /// when `c6` is not empty), the dispatch, then a wait for idle unless
        /// `chain` (the next dispatch reads the same inputs). In diagnose
        /// mode it is a submission of its own (launchAlone).
        fn launch(self: *Self, st: *a7xx.Stream, k: *const ir3_asm.Kernel, va: u64, c0: []const u32, c6: []const u32, groups: [3]u32, chain: bool, what: What) Error!void {
            if (self.options.diagnose) |log| return self.launchAlone(log, k, va, c0, c6, groups, what);
            try st.program(k, va);
            st.constants(0, c0);
            if (c6.len != 0) st.constants(6, c6);
            st.dispatch(k, groups);
            if (!chain) st.waitForIdle();
            self.dispatches += 1;
        }

        /// Diagnose mode's launch: what it is logged, then a stream of its
        /// own (set-up, program, constants, dispatch, idle, cache clean)
        /// submitted and waited for. A failure is logged and recorded
        /// (diag_failure), and is error.DeviceLost.
        fn launchAlone(self: *Self, log: *const fn ([]const u8) void, k: *const ir3_asm.Kernel, va: u64, c0: []const u32, c6: []const u32, groups: [3]u32, what: What) Error!void {
            var line: [256]u8 = undefined;
            const text = self.whatText(&line, what, groups);
            var st = a7xx.Stream{ .buf = self.ib.words() };
            st.computeSetup();
            try st.program(k, va);
            st.constants(0, c0);
            if (c6.len != 0) st.constants(6, c6);
            st.dispatch(k, groups);
            st.waitForIdle();
            st.cleanCaches();
            st.waitForIdle();
            st.check() catch return error.StreamFull;
            self.dev.toDevice(self.ib, 0, st.len * 4);
            self.dispatches += 1;
            log(text);
            const fence = self.dev.submit(self.ib, @intCast(st.len)) catch |e| return self.diagFailed(log, text, e);
            self.dev.wait(fence, self.options.diagnose_timeout_us) catch |e| {
                if (e != error.Timeout) return self.diagFailed(log, text, e);
                // (still waited for: until it is done the GPU may write the
                // state a CPU fallback would take over; the driver ends the
                // wait if the GPU hangs)
                var slow: [320]u8 = undefined;
                log(std.fmt.bufPrint(&slow, "lfm3-gpu: still running after {d} ms (a hang?): {s}", .{ self.options.diagnose_timeout_us / 1000, text }) catch "lfm3-gpu: still running");
                self.slow += 1;
                self.dev.wait(fence, std.math.maxInt(u64)) catch |e2| return self.diagFailed(log, text, e2);
            };
        }

        fn diagFailed(self: *Self, log: *const fn ([]const u8) void, text: []const u8, e: adreno.device.Error) Error {
            var line: [320]u8 = undefined;
            log(std.fmt.bufPrint(&line, "lfm3-gpu: FAILED ({s}): {s}", .{ @errorName(e), text }) catch "lfm3-gpu: FAILED");
            self.diag_failure = e;
            return error.DeviceLost;
        }

        /// "lfm3-gpu: dispatch 12, layer 2 of 24 (attention): matrix q4k x8,
        /// blk.2.attn_q.weight, tokens 0-7, groups 256x1x1".
        fn whatText(self: *const Self, buf: []u8, what: What, groups: [3]u32) []const u8 {
            var t = ir3.Text{ .buf = buf };
            t.print("lfm3-gpu: dispatch {d}, ", .{self.dispatches});
            if (self.at_layer) |li| {
                const l = &self.plan.layers[li];
                const kind = if (l.kind == .short_conv) "short conv" else if (l.sliding_window) "sliding attention" else "attention";
                t.print("layer {d} of {d} ({s})", .{ li, self.plan.layer_count, kind });
            } else t.s("output");
            t.print(": {s}", .{what.kernel});
            if (what.tensor) |ref| {
                if (ref.present()) {
                    const ti = &self.index.tensors[ref.index];
                    t.print(", {s}", .{ti.name[0..ti.name_len]});
                }
            }
            if (what.tokens != 0) {
                if (what.first == 0 and what.tokens == self.call_tokens) {
                    t.print(", {d} token{s}", .{ what.tokens, if (what.tokens == 1) "" else "s" });
                } else t.print(", tokens {d}-{d} of {d}", .{ what.first, what.first + what.tokens - 1, self.call_tokens });
            }
            t.print(", groups {d}x{d}x{d}", .{ groups[0], groups[1], groups[2] });
            return t.buf[0..t.len];
        }

        /// A wait for idle between dependent dispatches (in diagnose mode
        /// each one is waited for already).
        fn idle(self: *const Self, st: *a7xx.Stream) void {
            if (self.options.diagnose == null) st.waitForIdle();
        }

        /// The name of the kernel whose code is at `code_va` (an emulated
        /// device's fault names its kernel by address).
        pub fn kernelAt(self: *const Self, code_va: u64) []const u8 {
            inline for (0..MATRIX_VARIANTS) |t| {
                if (code_va == self.k.q4k_va[t]) return std.fmt.comptimePrint("matrix q4k x{d}", .{t + 1});
                if (code_va == self.k.q6k_va[t]) return std.fmt.comptimePrint("matrix q6k x{d}", .{t + 1});
            }
            if (code_va == self.k.norm_quant_va) return "norm+quant";
            if (code_va == self.k.quant_va) return "quant";
            if (code_va == self.k.residual_va) return "residual";
            if (code_va == self.k.swiglu_va) return "swiglu";
            if (code_va == self.k.conv_va) return "short conv";
            if (code_va == self.k.prepare_va) return "attention prepare";
            if (code_va == self.k.attention_va) return "attention";
            return "(not one of lfm3-gpu's kernels)";
        }

        /// Wait for a call's stream. One slower than options.timeout_us is
        /// counted and waited for still: until it is done the GPU may write
        /// the state a CPU fallback would take over, so only the driver ends
        /// the wait, with the work done or the GPU lost. (The device's wait
        /// must end by itself when the GPU hangs: Galaxy's do, the driver
        /// finding a fence that stopped moving.)
        fn finish(self: *Self, fence: adreno.device.Fence) adreno.device.Error!void {
            self.dev.wait(fence, self.options.timeout_us) catch |e| {
                if (e != error.Timeout) return e;
                self.slow += 1;
                return self.dev.wait(fence, std.math.maxInt(u64));
            };
        }

        /// A call that did not finish: its conv state put back (the GPU may
        /// have written part of it; KV rows past the position are written
        /// again by the next call).
        fn failed(self: *Self, c: *Cache, e: adreno.device.Error) Error {
            self.lost += 1;
            self.last_failure = e;
            const n = c.cpu.conv.len * 4;
            @memcpy(c.conv.cpu[0..n], self.conv_snapshot.cpu[0..n]);
            return error.DeviceLost;
        }

        /// The most positions one attention layer reads for a call that
        /// ends at `end`.
        fn span(self: *const Self, end: usize) usize {
            var most: usize = 0;
            for (self.plan.layers[0..self.plan.layer_count]) |*l| {
                if (l.kind != .attention) continue;
                most = @max(most, if (l.sliding_window) @min(end, self.plan.sliding_window) else end);
            }
            return most;
        }

        fn layer(self: *Self, st: *a7xx.Stream, l: *const lfm3.Layer, c: *const Cache, count: usize) Error!void {
            const plan = self.plan;
            const position = c.cpu.position;
            const h: u32 = plan.hidden_size;
            const n: u32 = @intCast(count);
            try self.normQuant(st, self.s.hidden.va, l.attn_norm, n);
            switch (l.kind) {
                .short_conv => {
                    try self.linear(st, l.in_proj, n, self.s.mixed.va);
                    const taps = try self.tensorAddress(l.conv);
                    const state = c.conv.va + @as(u64, l.slot) * (plan.conv_kernel - 1) * h * 4;
                    const cc = (kernels.ConvConsts{ .mixed = self.s.mixed.va, .taps = taps, .state = state, .out = self.s.mixer.va, .hidden = h, .tokens = n }).dwords();
                    try self.launch(st, &self.k.conv, self.k.conv_va, &cc, &.{}, .{ h / 64, 1, 1 }, false, .{ .kernel = "short conv", .tensor = l.conv, .tokens = n });
                    try self.quant(st, self.s.mixer.va, h, n);
                    try self.linear(st, l.out_proj, n, self.s.projected.va);
                },
                .attention => {
                    const hd: u32 = plan.head_size;
                    // q, k, v and the gate read the same activations: no wait between
                    try self.linearNoWait(st, l.attn_q, n, self.s.query.va);
                    try self.linearNoWait(st, l.attn_k, n, self.s.key.va);
                    try self.linearNoWait(st, l.attn_v, n, self.s.value.va);
                    try self.linear(st, l.attn_gate, n, self.s.gate.va);
                    const ac = kernels.AttnConsts{
                        .query = self.s.query.va,
                        .key = self.s.key.va,
                        .value = self.s.value.va,
                        .query_norm = try self.tensorAddress(l.attn_q_norm),
                        .key_norm = try self.tensorAddress(l.attn_k_norm),
                        .rope = if (l.sliding_window) self.s.rope_swa.va else self.s.rope_full.va,
                        .gate = self.s.gate.va,
                        .out = self.s.mixer.va,
                        .kv = c.kv.va,
                        .heads = plan.head_count,
                        .kv_heads = l.kv_head_count,
                        .head_size = hd,
                        .context = @intCast(c.cpu.context),
                        .slot = l.slot,
                        .max_kv_heads = plan.max_kv_head_count,
                        .first_position = @intCast(position),
                        .epsilon = plan.rms_norm_epsilon,
                        .window = if (l.sliding_window) plan.sliding_window else 0,
                    };
                    const ad = ac.dwords();
                    const ao = ac.outDwords();
                    try self.launch(st, &self.k.prepare, self.k.prepare_va, &ad, &.{}, .{ plan.head_count + 2 * @as(u32, l.kv_head_count), n, 1 }, false, .{ .kernel = "attention prepare", .tokens = n });
                    try self.launch(st, &self.k.attention, self.k.attention_va, &ad, &ao, .{ plan.head_count, n, 1 }, false, .{ .kernel = "attention", .tokens = n });
                    try self.quant(st, self.s.mixer.va, @intCast(plan.queryWidth()), n);
                    try self.linear(st, l.attn_output, n, self.s.projected.va);
                },
            }
            try self.residual(st, l.post_attention_norm, n);
            try self.normQuant(st, self.s.hidden.va, l.ffn_norm, n);
            try self.linearNoWait(st, l.ffn_gate, n, self.s.ffn_gate.va);
            try self.linear(st, l.ffn_up, n, self.s.ffn_up.va);
            const ff: u32 = plan.feed_forward_size;
            const sc = (kernels.QuantConsts{ .x = self.s.ffn_gate.va, .norm_weight = self.s.ffn_up.va, .act_q = self.s.act_q.va, .act_d = self.s.act_d.va, .act_sums = self.s.act_sums.va, .k = ff }).dwords();
            try self.launch(st, &self.k.swiglu, self.k.swiglu_va, &sc, &.{}, .{ ff / kernels.QK_K, n, 1 }, false, .{ .kernel = "swiglu+quant", .tokens = n });
            try self.linear(st, l.ffn_down, n, self.s.projected.va);
            try self.residual(st, l.post_ffw_norm, n);
        }

        /// RMSNorm `n` rows of hidden width at `x` into `normalized`, and
        /// quantize them into the activation arrays.
        fn normQuant(self: *Self, st: *a7xx.Stream, x: u64, norm: lfm3.TensorRef, n: u32) Error!void {
            const h = self.plan.hidden_size;
            const qc = (kernels.QuantConsts{ .x = x, .norm_weight = try self.tensorAddress(norm), .normalized = self.s.normalized.va, .act_q = self.s.act_q.va, .act_d = self.s.act_d.va, .act_sums = self.s.act_sums.va, .k = h, .epsilon = self.plan.rms_norm_epsilon }).dwords();
            try self.launch(st, &self.k.norm_quant, self.k.norm_quant_va, &qc, &.{}, .{ 1, n, 1 }, false, .{ .kernel = "norm+quant", .tensor = norm, .tokens = n });
        }

        fn quant(self: *Self, st: *a7xx.Stream, x: u64, width: u32, n: u32) Error!void {
            const qc = (kernels.QuantConsts{ .x = x, .act_q = self.s.act_q.va, .act_d = self.s.act_d.va, .act_sums = self.s.act_sums.va, .k = width }).dwords();
            try self.launch(st, &self.k.quant, self.k.quant_va, &qc, &.{}, .{ width / kernels.QK_K, n, 1 }, false, .{ .kernel = "quant", .tokens = n });
        }

        /// hidden += post_norm(projected) (sandwich norms) or + projected.
        fn residual(self: *Self, st: *a7xx.Stream, norm: lfm3.TensorRef, n: u32) Error!void {
            const h = self.plan.hidden_size;
            const w = if (self.plan.sandwich_norms) try self.tensorAddress(norm) else 0;
            const qc = (kernels.QuantConsts{ .x = self.s.projected.va, .norm_weight = w, .normalized = self.s.hidden.va, .act_q = 0, .act_d = 0, .act_sums = 0, .k = h, .epsilon = self.plan.rms_norm_epsilon }).dwords();
            try self.launch(st, &self.k.residual, self.k.residual_va, &qc, &.{}, .{ 1, n, 1 }, false, .{ .kernel = "residual", .tensor = if (self.plan.sandwich_norms) norm else null, .tokens = n });
        }

        fn linear(self: *Self, st: *a7xx.Stream, ref: lfm3.TensorRef, n: u32, out: u64) Error!void {
            try self.linearNoWait(st, ref, n, out);
            self.idle(st);
        }

        /// out[t][row] = W[row] . activations[t]: passes of up to 8 tokens.
        fn linearNoWait(self: *Self, st: *a7xx.Stream, ref: lfm3.TensorRef, n: u32, out: u64) Error!void {
            const m = try self.matrixInfo(ref);
            const blocks: u32 = @intCast(m.columns / kernels.QK_K);
            var first: u32 = 0;
            while (first < n) {
                const tokens = @min(n - first, MATRIX_VARIANTS);
                const k = if (m.q4) &self.k.q4k[tokens - 1] else &self.k.q6k[tokens - 1];
                const va = if (m.q4) self.k.q4k_va[tokens - 1] else self.k.q6k_va[tokens - 1];
                const mc = (kernels.MatrixConsts{
                    .weights = self.model.va + m.offset,
                    .act_q = self.s.act_q.va + @as(u64, first) * m.columns,
                    .act_d = self.s.act_d.va + @as(u64, first) * blocks * 4,
                    .act_sums = self.s.act_sums.va + @as(u64, first) * blocks * 32,
                    .out = out + @as(u64, first) * m.rows * 4,
                    .row_bytes = @intCast(m.row_bytes),
                    .blocks = blocks,
                    .rows = @intCast(m.rows),
                }).dwords();
                const name = if (m.q4) "matrix q4k" else "matrix q6k";
                try self.launch(st, k, va, &mc, &.{}, .{ @intCast(m.rows / kernels.MATRIX_ROWS_PER_GROUP), 1, 1 }, true, .{ .kernel = name, .tensor = ref, .first = first, .tokens = tokens });
                first += tokens;
            }
        }

        const MatrixInfo = struct { offset: u64, row_bytes: usize, rows: usize, columns: usize, q4: bool };

        fn matrixInfo(self: *const Self, ref: lfm3.TensorRef) Error!MatrixInfo {
            if (!ref.present()) return error.InvalidPlan;
            const t = &self.index.tensors[ref.index];
            if (t.dimension_count != 2 or (t.ggml_type != 12 and t.ggml_type != 14)) return error.Unsupported;
            const columns: usize = @intCast(t.dimensions[0]);
            const rows: usize = @intCast(t.dimensions[1]);
            const bb: usize = if (t.ggml_type == 12) kernels.Q4_K_BLOCK else kernels.Q6_K_BLOCK;
            return .{ .offset = t.file_offset, .row_bytes = columns / kernels.QK_K * bb, .rows = rows, .columns = columns, .q4 = t.ggml_type == 12 };
        }

        fn tensorAddress(self: *const Self, ref: lfm3.TensorRef) Error!u64 {
            if (!ref.present()) return error.InvalidPlan;
            return self.model.va + self.index.tensors[ref.index].file_offset;
        }

        fn vector(self: *const Self, ref: lfm3.TensorRef, n: usize) Error![]const f32 {
            const t = &self.index.tensors[ref.index];
            if (t.ggml_type != 0 or t.byte_size != n * 4) return error.InvalidPlan;
            const v: []const f32 = @alignCast(std.mem.bytesAsSlice(f32, self.model.cpu[@intCast(t.file_offset)..][0 .. n * 4]));
            return v;
        }

        /// What the kernels can run.
        fn supported(plan: *const lfm3.Plan, index: *const gguf.Index(tensor_capacity), options: Options) Error!void {
            const h = plan.hidden_size;
            // (every layer: a plan that leaves some out is lfm3_any's and the executor's)
            if (plan.skip != 0) return error.Unsupported;
            // (hidden widths of 1, 2, 4, 8 or 16 blocks: the row kernels' variants)
            if (h == 0 or h % kernels.QK_K != 0 or !std.math.isPowerOfTwo(h / kernels.QK_K) or h / kernels.QK_K > 16) return error.Unsupported;
            if (plan.feed_forward_size % kernels.QK_K != 0) return error.Unsupported;
            if (plan.queryWidth() % kernels.QK_K != 0) return error.Unsupported;
            if (plan.attention_layer_count > 0 and plan.head_size != 128) return error.Unsupported;
            if (plan.conv_layer_count > 0 and (plan.conv_kernel < 2 or plan.conv_kernel > 8)) return error.Unsupported;
            if (plan.attention_layer_count > 0 and (plan.head_count % @max(plan.max_kv_head_count, 1) != 0)) return error.Unsupported;
            if (options.max_batch == 0 or options.max_batch > 64) return error.Unsupported;
            if (!plan.output.present()) return error.Unsupported;
            for (index.tensors[0..index.tensor_count]) |*t| {
                if (t.dimension_count == 2 and (t.ggml_type == 12 or t.ggml_type == 14)) {
                    if (t.dimensions[1] % kernels.MATRIX_ROWS_PER_GROUP != 0) return error.Unsupported;
                }
                // (GPU loads of 16-byte rows; f32 vectors on 4)
                if (t.file_offset % 16 != 0) return error.Unsupported;
            }
        }
    };
}

fn argmax(v: []const f32) usize {
    var best: usize = 0;
    for (v, 0..) |x, i| {
        if (x > v[best]) best = i;
    }
    return best;
}

// The kernels whose shape depends on the model, picked at run time from
// the variants the model can need.
fn normQuantSource(waves: u32) []const u8 {
    return switch (waves) {
        inline 1, 2, 4, 8, 16 => |w| comptime kernels.quantSource(true, w),
        else => unreachable,
    };
}

fn residualSource(waves: u32, postnorm: bool) []const u8 {
    return switch (waves) {
        inline 1, 2, 4, 8, 16 => |w| if (postnorm) comptime kernels.residualSource(true, w) else comptime kernels.residualSource(false, w),
        else => unreachable,
    };
}

fn convSourceFor(taps: u32) []const u8 {
    return switch (taps) {
        inline 2...8 => |t| comptime kernels.convSource(t),
        else => comptime kernels.convSource(3),
    };
}
