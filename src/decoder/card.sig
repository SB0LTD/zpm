//! Layers of a model on an NVIDIA card, through nothing but its driver, with
//! their memory of what was read. cards.sig says which layers. The kernels
//! stand in card_kernels.sig.
const std = @import("std");
const builtin = @import("builtin");
const exported = @import("model_export");
const Pool = @import("task_pool").Pool;
const model = @import("model.sig");
const kernels = @import("card_kernels.sig");
const kept = @import("kept.sig");
const adapter = @import("adapter.sig");
const decoder = @import("decoder.sig");
const Storage = exported.Storage;
const Args = kernels.Args;

/// Tokens of a prompt read at once, at most.
pub const batch = 512;

pub const Error = error{
    /// The driver said no; `Card.trouble` says where.
    CardFailed,
    CardFull,
};

pub const Card = struct {
    driver: Driver = undefined,
    device: c_int = 0,
    context: ?*anyopaque = null,
    module: ?*anyopaque = null,
    functions: [kernel_count + team_count]?*anyopaque = undefined,
    memory: u64 = 0,
    /// The last call that failed, and what it said.
    call: []const u8 = "",
    code: c_int = 0,
    name_room: [128]u8 = @splat(0),
    log: [2048]u8 = undefined,
    words: [2300]u8 = undefined,

    const kernel_count = std.enums.values(kernels.Kernel).len;
    const team_count = std.enums.values(kernels.Team).len;
    // cuda.h
    const out_of_memory = 2;
    const attribute_major = 75;
    const jit_error_log = 5;
    const jit_error_log_bytes = 6;
    const blocking_sync = 4;

    /// The card at this place of the driver's list, without the kernels.
    pub fn open(c: *Card, driver: Driver, place: usize) (error{TooOld} || Error)!void {
        c.* = .{ .driver = driver };
        const d = &c.driver;
        try c.check("cuDeviceGet", d.cuDeviceGet(&c.device, @intCast(place)));
        try c.check("cuDeviceGetName", d.cuDeviceGetName(&c.name_room, c.name_room.len, c.device));
        var major: c_int = 0;
        try c.check("cuDeviceGetAttribute", d.cuDeviceGetAttribute(&major, attribute_major, c.device));
        // The first with tensor cores for bf16.
        if (major < 8) return error.TooOld;
        _ = d.cuDevicePrimaryCtxSetFlags_v2(c.device, blocking_sync);
        try c.check("cuDevicePrimaryCtxRetain", d.cuDevicePrimaryCtxRetain(&c.context, c.device));
        errdefer c.close();
        try c.here();
    }
    pub fn label(c: *const Card) []const u8 {
        return std.mem.sliceTo(&c.name_room, 0);
    }
    /// What this thread asks for next is for this card.
    fn here(c: *Card) Error!void {
        try c.check("cuCtxSetCurrent", c.driver.cuCtxSetCurrent(c.context));
    }
    /// The kernels.
    pub fn prepare(c: *Card) Error!void {
        const d = &c.driver;
        try c.here();
        c.log[0] = 0;
        const options = [_]c_int{ jit_error_log, jit_error_log_bytes };
        const values = [_]?*anyopaque{ &c.log, @ptrFromInt(c.log.len) };
        try c.check("cuModuleLoadDataEx", d.cuModuleLoadDataEx(&c.module, @embedFile("card_kernels.ptx"), options.len, &options, &values));
        inline for (comptime std.enums.values(kernels.Kernel), 0..) |k, i| try c.check("cuModuleGetFunction", d.cuModuleGetFunction(&c.functions[i], c.module, "decoder_" ++ @tagName(k)));
        inline for (comptime std.enums.values(kernels.Team), 0..) |k, i| try c.check("cuModuleGetFunction", d.cuModuleGetFunction(&c.functions[kernel_count + i], c.module, "decoder_" ++ @tagName(k)));
    }
    pub fn close(c: *Card) void {
        if (c.context == null) return;
        const code = c.code;
        c.release();
        c.code = code;
        if (c.module) |m| _ = c.driver.cuModuleUnload(m);
        _ = c.driver.cuDevicePrimaryCtxRelease_v2(c.device);
        c.module = null;
        c.context = null;
    }
    /// Gives the memory back; its failure is forgotten.
    pub fn release(c: *Card) void {
        _ = c.driver.cuCtxSetCurrent(c.context);
        if (c.memory != 0) _ = c.driver.cuMemFree_v2(c.memory);
        c.memory = 0;
        c.code = 0;
    }
    /// What failed last, for people who look for the reason.
    pub fn trouble(c: *Card) []const u8 {
        const log = if (std.mem.eql(u8, c.call, "cuModuleLoadDataEx")) std.mem.sliceTo(&c.log, 0) else "";
        return std.fmt.bufPrint(&c.words, "{s} gave {d} {s}", .{ c.call, c.code, log }) catch c.call;
    }
    fn check(c: *Card, call: []const u8, code: c_int) Error!void {
        if (code == 0) return;
        c.call = call;
        c.code = code;
        return if (code == out_of_memory) error.CardFull else error.CardFailed;
    }
    pub fn free(c: *Card) Error!u64 {
        try c.here();
        var left: usize = 0;
        var total: usize = 0;
        try c.check("cuMemGetInfo", c.driver.cuMemGetInfo_v2(&left, &total));
        return left;
    }
    fn zero(c: *Card, to: u64, bytes: u64) Error!void {
        try c.check("cuMemsetD8", c.driver.cuMemsetD8_v2(to, 0, bytes));
    }
    /// The bytes may change afterwards.
    fn put(c: *Card, to: u64, bytes: []const u8) Error!void {
        try c.check("cuMemcpyHtoD", c.driver.cuMemcpyHtoD_v2(to, bytes.ptr, bytes.len));
    }
    /// After all that was started before.
    fn get(c: *Card, bytes: []u8, from: u64) Error!void {
        try c.check("cuMemcpyDtoH", c.driver.cuMemcpyDtoH_v2(bytes.ptr, from, bytes.len));
    }
    fn wait(c: *Card) Error!void {
        try c.check("cuCtxSynchronize", c.driver.cuCtxSynchronize());
    }
    fn each(c: *Card, kernel: kernels.Kernel, items: usize, args: Args) Error!void {
        try c.start(@tagName(kernel), @backingInt(kernel), (items + kernels.block - 1) / kernels.block, kernels.block, items, args);
    }
    fn team(c: *Card, which: kernels.Team, args: Args) Error!void {
        const blocks = switch (which) {
            inline else => |w| @field(kernels.teams, @tagName(w)).blocks(args),
        };
        try c.start(@tagName(which), kernel_count + @as(usize, @backingInt(which)), blocks, kernels.threads, 0, args);
    }
    fn start(c: *Card, name: []const u8, function: usize, blocks: usize, threads: u32, items: usize, args: Args) Error!void {
        var a = args;
        var n: u32 = @intCast(items);
        var list: [a.p.len + a.n.len + a.f.len + 1]?*const anyopaque = undefined;
        for (&a.p, list[0..a.p.len]) |*x, *to| to.* = x;
        for (&a.n, list[a.p.len..][0..a.n.len]) |*x, *to| to.* = x;
        for (&a.f, list[a.p.len + a.n.len ..][0..a.f.len]) |*x, *to| to.* = x;
        list[list.len - 1] = &n;
        try c.check(name, c.driver.cuLaunchKernel(c.functions[function], @intCast(blocks), 1, 1, threads, 1, 1, 0, null, &list, null));
    }
};

fn argsOf(p: anytype, n: anytype, f: f32) Args {
    var a: Args = .{ .f = .{ f, 1 } };
    inline for (0..p.len) |i| a.p[i] = p[i];
    inline for (0..n.len) |i| a.n[i] = @intCast(n[i]);
    return a;
}

/// A matrix on the card.
const Held = struct {
    at: u64 = 0,
    kind: kernels.Kind = .f16,
    out: usize = 0,
    in: usize = 0,
    bias: u64 = 0,
    added: []const Pair = &.{},

    fn line(h: *const Held) usize {
        return kernels.lineBytes(h.kind, h.in);
    }
};
/// What an adapter adds; see `model.Added`.
const Pair = struct { adapter: usize, down: Held, up: Held, scale: f32 };
/// How a type lies on the card. Rare ones are opened to halves.
fn kindOf(t: model.Type) kernels.Kind {
    return switch (t) {
        .bf16 => .bf16,
        .q4_0 => .q4_0,
        .q8_0 => .q8_0,
        .q4_k => .q4_k,
        .q5_k => .q5_k,
        .q6_k => .q6_k,
        else => .f16,
    };
}
/// A layer of the model with the card's matrices and vectors.
const Layer = struct {
    q: Held,
    k: Held,
    v: Held,
    o: Held,
    gate: Held,
    up: Held,
    down: Held,
    /// Empty in a plain layer, and when the processor has the experts.
    router: Held,
    shared_gate: Held,
    shared_up: Held,
    shared_down: Held,
    shared_router: Held,
    attention_norm: u64,
    forward_norm: u64,
    after_attention: u64,
    after_forward: u64,
    q_norm: u64,
    k_norm: u64,
    /// Slot, keys then values, group.
    memory: u64,
};

pub const Part = struct {
    card: Card = .{},
    /// Null until it has its layers.
    m: ?*const model.Model = null,
    /// The first of its layers.
    first: usize = 0,
    layers: []Layer = &.{},
    /// It ends the model and has the output matrix.
    last: bool = true,
    /// As `Wish` has it.
    share: f32 = 0,
    norm: u64 = 0,
    out: Held = .{},
    plan: decoder.Plan = .{ .context = 0 },
    /// Tokens read at once, and those that need not be a prompt's.
    batch: usize = 0,
    lines: usize = 0,
    shape: kept.Shape = undefined,
    pairs: []Pair = &.{},
    pair_count: usize = 0,
    /// The largest rank of the adapters and length of what they give.
    rank: usize = 0,
    large: usize = 0,

    used: u64 = 0,
    room: u64 = 0,
    /// Of `used`: rooms to work in.
    work: u64 = 0,

    x: u64 = 0,
    fresh: u64 = 0,
    q: u64 = 0,
    k: u64 = 0,
    v: u64 = 0,
    heads: u64 = 0,
    gate: u64 = 0,
    up: u64 = 0,
    turns: u64 = 0,
    scores: u64 = 0,
    /// Slot and place of each row.
    rows: u64 = 0,
    /// Keys and values before they are rounded.
    loose: [2]u64 = .{ 0, 0 },
    /// How much each row gets of each adapter, and then a row of ones.
    shares: u64 = 0,
    ranked: u64 = 0,
    gained: u64 = 0,
    /// What goes into products: f32, or bf16 for a prompt.
    small: [2]u64 = .{ 0, 0 },
    normed: [2]u64 = .{ 0, 0 },
    mixed: [2]u64 = .{ 0, 0 },
    bent: [2]u64 = .{ 0, 0 },
    /// For experts: the router's scores; which experts each row goes to and
    /// their shares; the pairs of a row and an expert in the order of the
    /// experts, and the place of each pair there; what each pair gives.
    votes: u64 = 0,
    chosen: u64 = 0,
    parts: u64 = 0,
    order: u64 = 0,
    answers: u64 = 0,
    lists: []u32 = &.{},

    const staging_bytes = 16 << 20;
    pub const staging = staging_bytes;

    fn bytesOf(w: *const model.Matrix) u64 {
        return aligned(@as(u64, w.out) * kernels.lineBytes(kindOf(w.type), w.in));
    }
    fn aligned(bytes: u64) u64 {
        return std.mem.alignForward(u64, bytes, 256);
    }
    pub fn layerBytes(p: *const Part, m: *const model.Model, index: usize) u64 {
        const l: *const model.Layer = &m.layers[index];
        const without = decoder.expertsHere(m, p.plan, index);
        var all: u64 = aligned(p.plan.slots * p.shape.slotBytes());
        inline for (@typeInfo(model.Layer).@"struct".field_names) |name| {
            const x = &@field(l, name);
            if (@TypeOf(x) == *const model.Matrix) {
                if (!(model.ofExperts(name) and without)) {
                    all += bytesOf(x);
                    for (x.added) |*a| all += bytesOf(&a.down) + bytesOf(&a.up);
                }
            } else all += aligned(4 * x.len);
        }
        return all;
    }

    /// Whether the kernels can run this model.
    pub fn knows(m: *const model.Model, plan: decoder.Plan) bool {
        return kept.Shape.of(plan.kind, m.head, m.groups, plan.context).size <= 512 and m.width % 4 == 0 and m.head % 4 == 0;
    }
    pub fn begin(p: *Part, m: *const model.Model, plan: decoder.Plan) void {
        p.* = .{};
        p.plan = plan;
        p.lines = decoder.Decoder.linesOf(plan);
        p.batch = @max(@min(plan.batch, batch), p.lines);
        p.shape = .of(plan.kind, m.head, m.groups, plan.context);
        for (m.layers) |*l| inline for (@typeInfo(Layer).@"struct".field_names) |name| {
            if (@FieldType(Layer, name) == Held) for (@field(l, name).added) |*a| {
                p.rank = @max(p.rank, kernels.lineOf(a.down.out));
                p.large = @max(p.large, kernels.lineOf(a.up.out));
            };
        };
    }
    /// Bytes it takes beside its layers.
    pub fn fixed(p: *Part, m: *const model.Model) u64 {
        p.used = 0;
        return p.buffers(m) + if (p.last) bytesOf(&m.out) + aligned(4 * m.width) else 0;
    }
    /// Takes the memory for the layers from `first` to `end`: `used` bytes.
    pub fn reserve(p: *Part, m: *const model.Model, end: usize) Error!void {
        p.used = p.fixed(m);
        for (p.first..end) |i| p.used += p.layerBytes(m, i);
        try p.card.here();
        try p.card.check("cuMemAlloc", p.card.driver.cuMemAlloc_v2(&p.card.memory, p.used));
    }
    /// Its memory stands: the lists for so many layers.
    pub fn settle(p: *Part, m: *const model.Model, count: usize, space: *Storage) error{WorkspaceFull}!void {
        p.layers = try space.take(Layer, count);
        var pairs: usize = 0;
        for (m.layers[p.first..][0..count]) |*l| inline for (@typeInfo(Layer).@"struct".field_names) |name| {
            if (@FieldType(Layer, name) == Held) pairs += @field(l, name).added.len;
        };
        p.pairs = try space.take(Pair, pairs);
        p.lists = try space.take(u32, 3 * p.batch * p.usedOf(m));
        p.room = p.used;
        p.used = 0;
        p.m = m;
    }
    /// How many experts a row goes to on the card.
    fn usedOf(p: *const Part, m: *const model.Model) usize {
        return if (p.plan.experts_here < m.layers.len) m.experts_used else 0;
    }
    /// Gives the working rooms their places after `used`; returns their bytes.
    fn buffers(p: *Part, m: *const model.Model) u64 {
        const from = p.used;
        const width = kernels.lineOf(m.width);
        const wide = kernels.lineOf(m.heads * m.head);
        const narrow = kernels.lineOf(m.groups * m.head);
        const used = p.usedOf(m);
        const inner = @max(kernels.lineOf(m.inner), used * kernels.lineOf(m.expert_inner));
        const n = p.batch;
        const loose = if (p.plan.kind == .f16) 0 else 2 * n * m.groups * p.shape.size;
        const list = .{
            .{ &p.x, 4 * n * width },
            .{ &p.fresh, 4 * n * width },
            .{ &p.q, 4 * n * wide },
            .{ &p.k, 4 * n * narrow },
            .{ &p.v, 4 * n * narrow },
            .{ &p.heads, 2 * n * m.heads * p.shape.size },
            .{ &p.loose[0], loose },
            .{ &p.loose[1], loose },
            .{ &p.gate, 4 * n * inner },
            .{ &p.up, 4 * n * inner },
            .{ &p.turns, 2 * 4 * n * m.head },
            .{ &p.rows, 8 * n },
            .{ &p.scores, if (p.last) 4 * p.lines * m.vocabulary else 0 },
            .{ &p.normed[0], 4 * p.lines * width },
            .{ &p.normed[1], 2 * n * width },
            .{ &p.mixed[0], 4 * p.lines * wide },
            .{ &p.mixed[1], 2 * n * wide },
            .{ &p.bent[0], 4 * p.lines * inner },
            .{ &p.bent[1], 2 * n * inner },
            .{ &p.shares, 4 * n * (adapter.most + 1) },
            .{ &p.ranked, 4 * n * p.rank },
            .{ &p.small[0], 4 * p.lines * p.rank },
            .{ &p.small[1], 2 * n * p.rank },
            .{ &p.gained, 4 * n * p.large },
            .{ &p.votes, if (used > 0) 4 * n * m.experts else 0 },
            .{ &p.chosen, 4 * n * used },
            .{ &p.parts, 4 * n * used },
            .{ &p.order, 2 * 4 * n * used },
            .{ &p.answers, 4 * n * used * width },
        };
        inline for (list) |one| {
            one[0].* = p.card.memory + p.used;
            p.used += aligned(one[1]);
        }
        defer p.used = if (p.card.memory == 0) from else p.used;
        return p.used - from;
    }
    fn hold(p: *Part, bytes: u64) u64 {
        defer p.used += aligned(bytes);
        std.debug.assert(p.used + aligned(bytes) <= p.room);
        return p.card.memory + p.used;
    }

    /// Bytes of weights that `load` will bring over.
    pub fn weightBytes(p: *const Part) u64 {
        const m = p.m orelse return 0;
        var all: u64 = if (p.last) m.out.bytes.len else 0;
        for (m.layers[p.first..][0..p.layers.len], p.first..) |*l, i| inline for (@typeInfo(Layer).@"struct".field_names) |name| {
            if (@FieldType(Layer, name) == Held) {
                if (!(model.ofExperts(name) and decoder.expertsHere(m, p.plan, i))) {
                    const w = &@field(l, name);
                    all += w.bytes.len;
                    for (w.added) |*a| all += a.down.bytes.len + a.up.bytes.len;
                }
            }
        };
        return all;
    }
    /// `progress.more(bytes)` is called as it goes; `room`: `staging` bytes.
    pub fn load(p: *Part, pool: *Pool, room: []u8, progress: anytype) !void {
        const m = p.m.?;
        try p.card.here();
        p.work = p.buffers(m);
        try p.card.zero(p.card.memory, p.used);
        const ones: [batch]f32 = @splat(1);
        try p.card.put(p.shares + 4 * p.batch * adapter.most, std.mem.sliceAsBytes(ones[0..@min(batch, p.batch)]));
        p.pair_count = 0;
        if (p.last) {
            p.norm = try p.vector(m.norm);
            p.out = try p.matrix(&m.out, &.{}, pool, room, progress);
        }
        for (m.layers[p.first..][0..p.layers.len], p.layers, p.first..) |*from, *to, i| {
            const without = decoder.expertsHere(m, p.plan, i);
            to.* = .{
                .q = try p.matrix(&from.q, from.q_bias, pool, room, progress),
                .k = try p.matrix(&from.k, from.k_bias, pool, room, progress),
                .v = try p.matrix(&from.v, from.v_bias, pool, room, progress),
                .o = try p.matrix(&from.o, from.o_bias, pool, room, progress),
                .gate = if (without) .{} else try p.matrix(&from.gate, &.{}, pool, room, progress),
                .up = if (without) .{} else try p.matrix(&from.up, &.{}, pool, room, progress),
                .down = if (without) .{} else try p.matrix(&from.down, &.{}, pool, room, progress),
                .router = if (without) .{} else try p.matrix(&from.router, &.{}, pool, room, progress),
                .shared_gate = if (without) .{} else try p.matrix(&from.shared_gate, &.{}, pool, room, progress),
                .shared_up = if (without) .{} else try p.matrix(&from.shared_up, &.{}, pool, room, progress),
                .shared_down = if (without) .{} else try p.matrix(&from.shared_down, &.{}, pool, room, progress),
                .shared_router = if (without) .{} else try p.matrix(&from.shared_router, &.{}, pool, room, progress),
                .attention_norm = try p.vector(from.attention_norm),
                .forward_norm = try p.vector(from.forward_norm),
                .after_attention = try p.vector(from.after_attention),
                .after_forward = try p.vector(from.after_forward),
                .q_norm = try p.vector(from.q_norm),
                .k_norm = try p.vector(from.k_norm),
                .memory = p.hold(p.plan.slots * p.shape.slotBytes()),
            };
        }
    }
    fn vector(p: *Part, x: model.Vector) Error!u64 {
        if (x.len == 0) return 0;
        const to = p.hold(4 * x.len);
        try p.card.put(to, std.mem.sliceAsBytes(x));
        return to;
    }
    fn matrix(p: *Part, w: *const model.Matrix, bias: model.Vector, pool: *Pool, room: []u8, progress: anytype) !Held {
        if (w.out == 0) return .{};
        var h: Held = .{ .at = p.hold(bytesOf(w)), .kind = kindOf(w.type), .out = w.out, .in = w.in, .bias = try p.vector(bias) };
        const line = h.line();
        const rows = @max(1, staging_bytes / line);
        var i: usize = 0;
        while (i < w.out) : (i += rows) {
            const some = @min(rows, w.out - i);
            const lay: Lay = .{ .w = w, .kind = h.kind, .first = i, .count = some, .line = line, .to = room };
            pool.each((some + Lay.step - 1) / Lay.step, &lay);
            try p.card.put(h.at + i * line, room[0 .. some * line]);
            try progress.more(some * w.rowBytes());
        }
        const first = p.pair_count;
        p.pair_count += w.added.len;
        h.added = p.pairs[first..p.pair_count];
        for (w.added, p.pairs[first..p.pair_count]) |*a, *to| to.* = .{
            .adapter = a.adapter,
            .scale = a.scale,
            .down = try p.matrix(&a.down, &.{}, pool, room, progress),
            .up = try p.matrix(&a.up, &.{}, pool, room, progress),
        };
        return h;
    }
    /// Puts rows of the file as the kernels want them.
    const Lay = struct {
        const step = 16;
        w: *const model.Matrix,
        kind: kernels.Kind,
        first: usize,
        count: usize,
        line: usize,
        to: []u8,

        pub fn run(l: *const Lay, part: usize) void {
            for (part * step..@min(l.count, (part + 1) * step)) |i| layRow(l.kind, l.w.type, l.w.row(l.first + i), l.w.in, l.to[i * l.line ..][0..l.line]);
        }
    };

    /// Bytes of a group's memory, for the disk and back; `layer` counts from
    /// the model's first.
    pub fn take(p: *Part, layer: usize, slot: usize, group: usize, at: usize, to: []u8) Error!void {
        try p.card.here();
        try p.card.get(to, p.placed(layer, slot, group) + at);
    }
    pub fn put(p: *Part, layer: usize, slot: usize, group: usize, at: usize, from: []const u8) Error!void {
        try p.card.here();
        try p.card.put(p.placed(layer, slot, group) + at, from);
    }
    fn placed(p: *const Part, layer: usize, slot: usize, group: usize) u64 {
        return p.layers[layer - p.first].memory + slot * p.shape.slotBytes() + group * p.shape.groupBytes();
    }

    /// Takes what stands in `x` (a row of numbers for each token) through the
    /// layers, with the cosines and sines of `turns`, whose second table
    /// begins `table_line` rows later. The scores go to `to`, or what the
    /// layers made of the tokens back to `x` for the next card. Meanwhile `x`
    /// is free for rows on their way to `host`, which has the experts that are
    /// not here.
    pub fn read(p: *Part, x: []f32, turns: []const [2]f32, table_line: usize, ask: decoder.Ask, strengths: []const decoder.Strengths, host: anytype, taps: ?*const @import("head.sig").Taps, stop: anytype, to: []f32) (error{Cancelled} || Error)!void {
        const m = p.m.?;
        const c = &p.card;
        const n = ask.rows.len;
        const kind: u32 = @backingInt(@as(kernels.Store, if (ask.prompt) .bf16 else .f32));
        const how = @intFromBool(ask.prompt);
        const width = kernels.lineOf(m.width);
        const wide = kernels.lineOf(m.heads * m.head);
        const narrow = kernels.lineOf(m.groups * m.head);
        const inner = kernels.lineOf(m.inner);
        const turned = m.turns[0].len;
        const bend: u32 = @backingInt(m.family.bend);
        const neighbours = @intFromBool(m.family.turn == .neighbours);
        const size = p.shape.size;
        const both = 2 * m.groups;
        try c.here();
        try p.bring(p.x, x);
        try c.put(p.rows, std.mem.sliceAsBytes(ask.rows));
        const tables: usize = if (m.family.wide_every > 0) 2 else 1;
        for (0..tables) |i| try c.put(p.turns + 8 * i * p.batch * turned, std.mem.sliceAsBytes(turns[i * table_line * turned ..][0 .. n * turned]));
        var work: Work = .{ .n = n, .prompt = ask.prompt };
        if (p.pairs.len > 0) for (&work.wanted, 0..) |*wanted, i| {
            var shares: [batch]f32 = undefined;
            for (ask.rows, shares[0..n]) |row, *share| {
                share.* = strengths[row.slot][i];
                if (share.* != 0) wanted.* = true;
            }
            if (wanted.*) try c.put(p.shares + 4 * p.batch * i, std.mem.sliceAsBytes(shares[0..n]));
        };
        // What the last part gave is added where the next begins.
        var given: u64 = 0;
        for (p.layers, 0..) |*l, i| {
            // The card is not far behind, so that a stop comes soon.
            if (ask.prompt and i % 4 == 0) try c.wait();
            if (stop.now()) return error.Cancelled;
            const near = m.near(p.first + i);
            const table = p.turns + 8 * p.batch * turned * @intFromBool(near and tables > 1);
            const sees = if (near) m.window else 1 << 30;
            const values = l.memory + m.groups * p.shape.groupBytes();
            const pairs = n * m.head / 2;
            try p.join(p.x, given, l.attention_norm, p.normed[how], n, kind);
            if (taps) |t| if (t.wants(p.first + i)) {
                try p.fetch(t.room[0 .. n * m.width], p.x);
                t.keep(p.first + i, t.room[0 .. n * m.width], m.width);
            };
            try p.times(&work, p.normed[how], width, &.{ .{ .h = &l.q, .to = p.q, .line = wide }, .{ .h = &l.k, .to = p.k, .line = narrow }, .{ .h = &l.v, .to = p.v, .line = narrow } });
            const turning = if (m.still(p.first + i)) 0 else turned;
            if (l.q_norm != 0 and m.family.norms_after) {
                try c.team(.norm, argsOf(.{ p.q, l.q_norm, p.q }, .{ m.heads * m.head, n, 1, wide, wide, 0 }, m.eps));
                try c.team(.norm, argsOf(.{ p.k, l.k_norm, p.k }, .{ m.groups * m.head, n, 1, narrow, narrow, 0 }, m.eps));
            } else if (l.q_norm != 0) {
                try c.team(.norm, argsOf(.{ p.q, l.q_norm, p.q }, .{ m.head, n * m.heads, m.heads, wide, wide, 0 }, m.eps));
                try c.team(.norm, argsOf(.{ p.k, l.k_norm, p.k }, .{ m.head, n * m.groups, m.groups, narrow, narrow, 0 }, m.eps));
            }
            try c.each(.turn, pairs * m.heads, argsOf(.{ p.q, p.heads, table }, .{ m.head, m.heads, wide, neighbours, n, 0, size, turning }, 0));
            if (p.plan.kind == .f16) {
                try c.each(.turn, pairs * m.groups, argsOf(.{ p.k, l.memory, table, p.v, values, p.rows }, .{ m.head, m.groups, narrow, neighbours, p.plan.context, both, size, turning }, 0));
            } else {
                try c.each(.turn, pairs * m.groups, argsOf(.{ p.k, p.loose[0], table, p.v, p.loose[1] }, .{ m.head, m.groups, narrow, neighbours, n, 0, size, turning }, 0));
                for (p.loose, [2]u64{ l.memory, values }) |from, held| try c.each(.keep, size / kept.block * m.groups * n, argsOf(.{ from, held, p.rows }, .{ size, m.groups, n, p.plan.context, both, @backingInt(p.plan.kind) }, 0));
            }
            var a = argsOf(.{ p.heads, l.memory, values, p.mixed[how], p.rows }, .{ n, ask.rows[0].place, size, m.heads, m.heads / m.groups, wide, m.head, p.plan.context, kind, sees, both, ask.rows[0].slot }, m.score_scale);
            if (ask.prompt) a.p[4] = 0;
            a.p[5] = p.plan.block - 1;
            a.f[1] = m.attention_cap;
            try c.team(switch (p.plan.kind) {
                inline else => |k| if (ask.prompt) @field(kernels.Team, "attend_" ++ @tagName(k)) else @field(kernels.Team, "look_" ++ @tagName(k)),
            }, a);
            try p.times(&work, p.mixed[how], wide, &.{.{ .h = &l.o, .to = p.fresh, .line = width }});
            if (l.after_attention != 0) try c.team(.norm, argsOf(.{ p.fresh, l.after_attention, p.fresh }, .{ m.width, n, 1, width, width, 0 }, m.eps));

            if (decoder.expertsHere(m, p.plan, p.first + i)) {
                try p.join(p.x, p.fresh, l.forward_norm, p.fresh, n, 0);
                try p.fetch(x, p.fresh);
                host.experts(p.first + i, x);
                try p.bring(p.fresh, x);
            } else {
                try p.join(p.x, p.fresh, l.forward_norm, p.normed[how], n, kind);
                if (l.router.out > 0) {
                    try p.experts(&work, l, p.first + i, ask);
                } else {
                    try p.times(&work, p.normed[how], width, &.{ .{ .h = &l.gate, .to = p.gate, .line = inner }, .{ .h = &l.up, .to = p.up, .line = inner } });
                    try c.each(.gated, n * inner, argsOf(.{ p.gate, p.up, p.bent[how] }, .{ kind, bend }, 0));
                    try p.times(&work, p.bent[how], inner, &.{.{ .h = &l.down, .to = p.fresh, .line = width }});
                }
            }
            if (l.after_forward != 0) try c.team(.norm, argsOf(.{ p.fresh, l.after_forward, p.fresh }, .{ m.width, n, 1, width, width, 0 }, m.eps));
            given = p.fresh;
        }
        if (!p.last) {
            try p.join(p.x, given, 0, p.fresh, n, 0);
            return p.fetch(x, p.x);
        }
        var i: usize = switch (ask.scores) {
            .none => n,
            .last => n - 1,
            .each => 0,
        };
        var done: usize = 0;
        while (i < n) {
            const now = @min(p.lines, n - i);
            try p.join(p.x + 4 * i * width, given + 4 * i * width, p.norm, p.normed[0], now, 0);
            const last: Work = .{ .n = now, .prompt = false };
            try p.times(&last, p.normed[0], width, &.{.{ .h = &p.out, .to = p.scores, .line = m.vocabulary }});
            try c.get(std.mem.sliceAsBytes(to[done * m.vocabulary ..][0 .. now * m.vocabulary]), p.scores);
            i += now;
            done += now;
        }
        if (stop.now()) return error.Cancelled;
    }
    /// The scores of rows that went through a norm already. Only on the last
    /// card, between two passes.
    pub fn wordsOf(p: *Part, n: usize, x: []const f32, to: []f32) Error!void {
        const m = p.m.?;
        const c = &p.card;
        try c.here();
        var done: usize = 0;
        while (done < n) {
            const now = @min(p.lines, n - done);
            try p.bring(p.normed[0], x[done * m.width ..][0 .. now * m.width]);
            const last: Work = .{ .n = now, .prompt = false };
            try p.times(&last, p.normed[0], kernels.lineOf(m.width), &.{.{ .h = &p.out, .to = p.scores, .line = m.vocabulary }});
            try c.get(std.mem.sliceAsBytes(to[done * m.vocabulary ..][0 .. now * m.vocabulary]), p.scores);
            done += now;
        }
    }
    /// Rows as the processor has them, with nothing past the end of each.
    fn bring(p: *Part, to: u64, x: []const f32) Error!void {
        const width = p.m.?.width;
        const line = kernels.lineOf(width);
        if (line == width) return p.card.put(to, std.mem.sliceAsBytes(x));
        for (0..x.len / width) |i| try p.card.put(to + 4 * i * line, std.mem.sliceAsBytes(x[i * width ..][0..width]));
    }
    fn fetch(p: *Part, x: []f32, from: u64) Error!void {
        const width = p.m.?.width;
        const line = kernels.lineOf(width);
        if (line == width) return p.card.get(std.mem.sliceAsBytes(x), from);
        for (0..x.len / width) |i| try p.card.get(std.mem.sliceAsBytes(x[i * width ..][0..width]), from + 4 * i * line);
    }
    /// Adds what a part of a layer gave to the `n` rows at `x`; their norm
    /// goes to `to`, which may be `given`.
    fn join(p: *Part, x: u64, given: u64, gain: u64, to: u64, n: usize, kind: u32) Error!void {
        const m = p.m.?;
        const width = kernels.lineOf(m.width);
        var a = argsOf(.{ x, gain, to, given }, .{ m.width, n, 1, width, width, kind }, m.eps);
        a.f[1] = m.part_gain;
        try p.card.team(if (gain == 0) .pass else .norm, a);
    }
    /// Each row at `normed` goes to the few experts that its router likes
    /// most; their answers, by their shares, go to `fresh`.
    fn experts(p: *Part, w: *const Work, l: *const Layer, index: usize, ask: decoder.Ask) Error!void {
        const m = p.m.?;
        const c = &p.card;
        const used = m.experts_used;
        const pairs = w.n * used;
        const width = kernels.lineOf(m.width);
        const inner = kernels.lineOf(l.down.in);
        const bend: u32 = @backingInt(m.family.bend);
        const how = @intFromBool(w.prompt);
        try p.times(w, p.normed[how], width, &.{.{ .h = &l.router, .to = p.votes, .line = m.experts }});
        const told = if (ask.choices) |x| x.given else false;
        if (told) {
            for (ask.rows, 0..) |row, i| @memcpy(p.lists[i * used ..][0..used], ask.choices.?.of(index, row.place));
            try c.put(p.chosen, std.mem.sliceAsBytes(p.lists[0..pairs]));
        }
        try c.each(.choose, w.n, argsOf(.{ p.votes, p.chosen, p.parts }, .{ m.experts, used, @intFromBool(m.family.shared), @intFromBool(told) }, 0));
        if (ask.choices) |x| if (!told) {
            try c.get(std.mem.sliceAsBytes(p.lists[0..pairs]), p.chosen);
            for (ask.rows, 0..) |row, i| @memcpy(x.of(index, row.place), p.lists[i * used ..][0..used]);
        };
        var where: u64 = 0;
        if (w.prompt) {
            // The rows of one expert go together: the processor sorts the
            // pairs by expert.
            const chosen = p.lists[0..pairs];
            const order = p.lists[pairs..][0..pairs];
            const places = p.lists[2 * pairs ..][0..pairs];
            try c.get(std.mem.sliceAsBytes(chosen), p.chosen);
            var first: [model.most_experts + 1]u32 = @splat(0);
            for (chosen) |e| first[e + 1] += 1;
            for (1..m.experts + 1) |e| first[e] += first[e - 1];
            var next = first;
            for (chosen, places, 0..) |e, *to, pair| {
                to.* = next[e];
                order[next[e]] = @intCast(pair);
                next[e] += 1;
            }
            try c.put(p.order, std.mem.sliceAsBytes(p.lists[pairs..][0 .. 2 * pairs]));
            where = p.order + 4 * pairs;
            for (0..m.experts) |e| {
                const from: usize = first[e];
                const n = first[e + 1] - from;
                if (n == 0) continue;
                try p.expert(&l.gate, e, p.normed[1], width, p.order + 4 * from, n, p.gate + 4 * from * inner, inner);
                try p.expert(&l.up, e, p.normed[1], width, p.order + 4 * from, n, p.up + 4 * from * inner, inner);
            }
            try c.each(.gated, pairs * inner, argsOf(.{ p.gate, p.up, p.bent[1] }, .{ @backingInt(kernels.Store.bf16), bend }, 0));
            for (0..m.experts) |e| {
                const from: usize = first[e];
                const n = first[e + 1] - from;
                if (n > 0) try p.expert(&l.down, e, p.bent[1] + 2 * from * inner, inner, 0, n, p.answers + 4 * from * width, width);
            }
        } else {
            try p.pairTimes(&l.gate, p.normed[0], width, pairs, used, p.gate, inner);
            try p.pairTimes(&l.up, p.normed[0], width, pairs, used, p.up, inner);
            try c.each(.gated, pairs * inner, argsOf(.{ p.gate, p.up, p.bent[0] }, .{ @backingInt(kernels.Store.f32), bend }, 0));
            try p.pairTimes(&l.down, p.bent[0], inner, pairs, 1, p.answers, width);
        }
        try c.each(.blend, w.n * width, argsOf(.{ p.answers, where, p.parts, p.fresh }, .{ width, used }, 0));
        if (l.shared_router.out == 0) return;
        const kind: u32 = @backingInt(@as(kernels.Store, if (w.prompt) .bf16 else .f32));
        const line = kernels.lineOf(l.shared_down.in);
        try p.times(w, p.normed[how], width, &.{ .{ .h = &l.shared_gate, .to = p.gate, .line = line }, .{ .h = &l.shared_up, .to = p.up, .line = line }, .{ .h = &l.shared_router, .to = p.votes, .line = 1 } });
        try c.each(.gated, w.n * line, argsOf(.{ p.gate, p.up, p.bent[how] }, .{ kind, bend }, 0));
        try p.times(w, p.bent[how], line, &.{.{ .h = &l.shared_down, .to = p.answers, .line = width }});
        try c.each(.mix, w.n * width, argsOf(.{ p.answers, p.fresh, p.fresh, p.votes }, .{ width, 0, 1 }, 1));
    }
    /// The product of `n` rows with the matrix of one expert. `order`: which
    /// pairs they are, when `x` has a line for each row of the prompt.
    fn expert(p: *Part, h: *const Held, e: usize, x: u64, x_line: usize, order: u64, n: usize, to: u64, line: usize) Error!void {
        const m = p.m.?;
        const some = h.out / m.experts;
        try p.card.team(teamOf("product_", h.kind), argsOf(.{ h.at + e * some * h.line(), x, 0, to, order }, .{ h.in, some, n, h.line(), x_line, line, m.experts_used }, 0));
    }
    /// The product of each pair with the matrix of its own expert; `same`
    /// pairs one after the other share a line of `x`.
    fn pairTimes(p: *Part, h: *const Held, x: u64, x_line: usize, pairs: usize, same: usize, to: u64, line: usize) Error!void {
        var a = argsOf(.{ x, h.at, 0, to }, .{ h.in, h.line(), h.out / p.m.?.experts, 0, 0, x_line, line, 0, 0, 1, pairs, same }, 0);
        a.p[7] = p.chosen;
        try p.card.team(teamOf("expert_", h.kind), a);
    }
    /// Rows that go through the products together, and which adapters any of
    /// them asks for.
    const Work = struct { n: usize, prompt: bool, wanted: [adapter.most]bool = @splat(false) };
    const Job = struct { h: *const Held, to: u64, line: usize };
    /// The products of the rows at `x`, whose lines hold `x_line` numbers,
    /// with up to three matrices, and what the adapters add to them.
    fn times(p: *Part, w: *const Work, x: u64, x_line: usize, jobs: []const Job) Error!void {
        try p.plainTimes(w, x, x_line, jobs);
        const how = @intFromBool(w.prompt);
        const kind: u32 = @backingInt(@as(kernels.Store, if (w.prompt) .bf16 else .f32));
        for (jobs) |*j| for (j.h.added) |*a| if (w.wanted[a.adapter]) {
            const rank = kernels.lineOf(a.down.out);
            try p.plainTimes(w, x, x_line, &.{.{ .h = &a.down, .to = p.ranked, .line = rank }});
            try p.card.each(.mix, w.n * rank, argsOf(.{ p.ranked, 0, p.small[how], p.shares + 4 * p.batch * a.adapter }, .{ rank, kind }, a.scale));
            try p.plainTimes(w, p.small[how], rank, &.{.{ .h = &a.up, .to = p.gained, .line = j.line }});
            try p.card.each(.mix, w.n * j.line, argsOf(.{ p.gained, j.to, j.to, p.shares + 4 * p.batch * adapter.most }, .{ j.line, 0 }, 1));
        };
    }
    fn plainTimes(p: *Part, w: *const Work, x: u64, x_line: usize, jobs: []const Job) Error!void {
        if (w.prompt) {
            for (jobs) |j| {
                const h = j.h;
                try p.card.team(teamOf("product_", h.kind), argsOf(.{ h.at, x, h.bias, j.to }, .{ h.in, h.out, w.n, h.line(), x_line, j.line }, 0));
            }
            return;
        }
        // Those of one kind go together: the card is busier so.
        var done: [3]bool = @splat(false);
        for (jobs, 0..) |first, i| if (!done[i]) {
            var a = argsOf(.{x}, .{ first.h.in, first.h.line(), 0, 0, 0, x_line }, 0);
            var count: usize = 0;
            for (jobs[i..], done[i..jobs.len]) |j, *d| if (j.h.kind == first.h.kind) {
                a.p[1 + 3 * count ..][0..3].* = .{ j.h.at, j.h.bias, j.to };
                a.n[2 + count] = @intCast(j.h.out);
                a.n[6 + count] = @intCast(j.line);
                count += 1;
                d.* = true;
            };
            var from: usize = 0;
            while (from < w.n) : (from += kernels.together) {
                a.n[9] = @intCast(@min(kernels.together, w.n - from));
                try p.card.team(if (a.n[9] == 1) teamOf("vector_", first.h.kind) else teamOf("vectors_", first.h.kind), a);
                a.p[0] += 4 * kernels.together * x_line;
                for (0..count) |k| a.p[3 + 3 * k] += 4 * kernels.together * a.n[6 + k];
            }
        };
    }
    fn teamOf(comptime what: []const u8, kind: kernels.Kind) kernels.Team {
        return switch (kind) {
            inline else => |k| @field(kernels.Team, what ++ @tagName(k)),
        };
    }
    pub fn close(p: *Part) void {
        p.card.close();
        p.m = null;
    }
};

pub fn layRow(kind: kernels.Kind, t: model.Type, row: []const u8, in: usize, to: []u8) void {
    const n = kernels.lineOf(in);
    // Bytes of a block, and its parts: from, length, and where they begin.
    const Piece = struct { usize, usize, usize };
    const size: usize, const pieces: []const Piece = switch (kind) {
        .q4_0 => .{ 18, &.{ .{ 2, 16, 0 }, .{ 0, 2, n / 2 } } },
        .q8_0 => .{ 34, &.{ .{ 2, 32, 0 }, .{ 0, 2, n } } },
        .q6_k => .{ 210, &.{ .{ 0, 128, 0 }, .{ 128, 64, n / 2 }, .{ 192, 16, n / 4 * 3 }, .{ 208, 2, n / 4 * 3 + n / 16 } } },
        else => {
            @memset(to[2 * @min(in, to.len / 2) ..], 0);
            if (kind != .f16 or t == .f16) return @memcpy(to[0..row.len], row);
            const whole: [*]f16 = @ptrCast(@alignCast(to.ptr));
            var open: [@import("rows.sig").most_in]f32 = undefined;
            // The type and the length were checked when the file was opened.
            exported.quantize.decodeRow(t, row, open[0..in]) catch unreachable;
            for (open[0..in], whole[0..in]) |x, *h| h.* = @floatCast(x);
            return;
        },
    };
    @memset(to, 0);
    for (0..row.len / size) |b| for (pieces) |x| @memcpy(to[x[2] + b * x[1] ..][0..x[1]], row[b * size + x[0] ..][0..x[1]]);
}

const Library = opaque {};
extern "kernel32" fn LoadLibraryExA([*:0]const u8, ?*anyopaque, u32) callconv(.winapi) ?*Library;
extern "kernel32" fn GetProcAddress(*Library, [*:0]const u8) callconv(.winapi) ?*const anyopaque;

/// Names and types from cuda.h; the versions are what its macros choose.
pub const Driver = struct {
    cuInit: *const fn (u32) callconv(.c) c_int,
    cuDeviceGetCount: *const fn (*c_int) callconv(.c) c_int,
    cuDeviceGet: *const fn (*c_int, c_int) callconv(.c) c_int,
    cuDeviceGetName: *const fn ([*]u8, c_int, c_int) callconv(.c) c_int,
    cuDeviceGetLuid: *const fn (*[8]u8, *c_uint, c_int) callconv(.c) c_int,
    cuDeviceGetAttribute: *const fn (*c_int, c_int, c_int) callconv(.c) c_int,
    cuDevicePrimaryCtxRetain: *const fn (*?*anyopaque, c_int) callconv(.c) c_int,
    cuDevicePrimaryCtxRelease_v2: *const fn (c_int) callconv(.c) c_int,
    cuDevicePrimaryCtxSetFlags_v2: *const fn (c_int, u32) callconv(.c) c_int,
    cuCtxSetCurrent: *const fn (?*anyopaque) callconv(.c) c_int,
    cuCtxSynchronize: *const fn () callconv(.c) c_int,
    cuMemGetInfo_v2: *const fn (*usize, *usize) callconv(.c) c_int,
    cuMemAlloc_v2: *const fn (*u64, usize) callconv(.c) c_int,
    cuMemFree_v2: *const fn (u64) callconv(.c) c_int,
    cuMemsetD8_v2: *const fn (u64, u8, usize) callconv(.c) c_int,
    cuMemcpyHtoD_v2: *const fn (u64, *const anyopaque, usize) callconv(.c) c_int,
    cuMemcpyDtoH_v2: *const fn (*anyopaque, u64, usize) callconv(.c) c_int,
    cuModuleLoadDataEx: *const fn (*?*anyopaque, *const anyopaque, u32, [*]const c_int, [*]const ?*anyopaque) callconv(.c) c_int,
    cuModuleUnload: *const fn (?*anyopaque) callconv(.c) c_int,
    cuModuleGetFunction: *const fn (*?*anyopaque, ?*anyopaque, [*:0]const u8) callconv(.c) c_int,
    cuLaunchKernel: *const fn (?*anyopaque, u32, u32, u32, u32, u32, u32, u32, ?*anyopaque, [*]const ?*const anyopaque, ?*anyopaque) callconv(.c) c_int,

    pub fn load() ?Driver {
        if (builtin.os.tag != .windows) return null;
        const system_folder_only = 0x800;
        const library = LoadLibraryExA("nvcuda.dll", null, system_folder_only) orelse return null;
        var d: Driver = undefined;
        inline for (@typeInfo(Driver).@"struct".field_names) |name| @field(d, name) = @ptrCast(GetProcAddress(library, name) orelse return null);
        return d;
    }
    pub fn devices(d: *const Driver) usize {
        var count: c_int = 0;
        if (d.cuInit(0) != 0 or d.cuDeviceGetCount(&count) != 0 or count < 1) return 0;
        return @intCast(count);
    }
    /// The place of a card in the driver's list of `count`.
    pub fn find(d: *const Driver, name: Name, count: usize) ?usize {
        const wanted = switch (name) {
            .index => |i| return if (i < count) i else null,
            .luid => |x| x,
        };
        for (0..count) |i| {
            var device: c_int = 0;
            var bytes: [8]u8 = undefined;
            var nodes: c_uint = 0;
            if (d.cuDeviceGet(&device, @intCast(i)) == 0 and d.cuDeviceGetLuid(&bytes, &nodes, device) == 0 and std.mem.readInt(u64, &bytes, .little) == wanted) return i;
        }
        return null;
    }
    const Name = @import("cards.sig").Wish.Name;
};
