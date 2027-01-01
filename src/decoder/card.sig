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
const watching = @import("card_look.sig");
const form = @import("look_form.sig");
const Rounds = @import("card_rounds.sig").Rounds;
const Times = @import("card_times.sig").Times;
const card_book = @import("card_book.sig");
const Book = card_book.Book;
const pages = @import("pages.sig");
const Look = @import("look.sig").Look;
const Drafter = @import("dflash.sig").Drafter;
const Op = @import("look.sig").Op;
const Storage = exported.Storage;
const Args = kernels.Args;

/// Tokens of a prompt read at once, if nothing is said.
pub const usual_batch = 512;
/// And at most: a large card is better used by more at once.
pub const batch = 1024 + 192;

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
    /// Told of every kernel, when somebody wants to know how long they take.
    times: ?*Times = null,
    /// The processor asks the card all the time whether it is done, instead of
    /// sleeping until then: a pass is over sooner, and a core is never free.
    /// Set before `open`.
    spin: bool = false,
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
    const spins = 1;
    const blocking_sync = 4;

    /// The card at this place of the driver's list, without the kernels.
    pub fn open(c: *Card, driver: Driver, place: usize) (error{TooOld} || Error)!void {
        c.* = .{ .driver = driver, .spin = c.spin };
        const d = &c.driver;
        try c.check("cuDeviceGet", d.cuDeviceGet(&c.device, @intCast(place)));
        try c.check("cuDeviceGetName", d.cuDeviceGetName(&c.name_room, c.name_room.len, c.device));
        var major: c_int = 0;
        try c.check("cuDeviceGetAttribute", d.cuDeviceGetAttribute(&major, attribute_major, c.device));
        // The first with tensor cores for bf16.
        if (major < 8) return error.TooOld;
        _ = d.cuDevicePrimaryCtxSetFlags_v2(c.device, if (c.spin) spins else blocking_sync);
        try c.check("cuDevicePrimaryCtxRetain", d.cuDevicePrimaryCtxRetain(&c.context, c.device));
        errdefer c.close();
        try c.here();
    }
    pub fn label(c: *const Card) []const u8 {
        return std.mem.sliceTo(&c.name_room, 0);
    }
    /// A kernel of another program that this card has loaded.
    pub fn launch(c: *Card, name: []const u8, function: ?*anyopaque, blocks: usize, threads: u32, items: usize, args: Args) Error!void {
        try c.start(name, function, blocks, threads, items, args);
    }
    /// What stands on the card, after all that was started before.
    pub fn fetch(c: *Card, bytes: []u8, from: u64) Error!void {
        try c.get(bytes, from);
    }
    /// What this thread asks for next is for this card.
    pub fn here(c: *Card) Error!void {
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
    pub fn check(c: *Card, call: []const u8, code: c_int) Error!void {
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
    pub fn put(c: *Card, to: u64, bytes: []const u8) Error!void {
        try c.check("cuMemcpyHtoD", c.driver.cuMemcpyHtoD_v2(to, bytes.ptr, bytes.len));
    }
    /// After all that was started before.
    pub fn get(c: *Card, bytes: []u8, from: u64) Error!void {
        if (c.times) |t| t.mark(c, Times.copy);
        defer if (c.times) |t| t.mark(c, Times.idle);
        try c.check("cuMemcpyDtoH", c.driver.cuMemcpyDtoH_v2(bytes.ptr, from, bytes.len));
    }
    pub fn wait(c: *Card) Error!void {
        try c.check("cuCtxSynchronize", c.driver.cuCtxSynchronize());
    }
    /// Whether what stands on `other` can be copied here without a way
    /// through system memory.
    fn reaches(c: *Card, other: *const Card) bool {
        if (c.device == other.device) return true;
        var can: c_int = 0;
        if (c.driver.cuDeviceCanAccessPeer(&can, c.device, other.device) != 0 or can == 0) return false;
        const already = 704;
        const code = if (c.driver.cuCtxSetCurrent(c.context) != 0) 1 else c.driver.cuCtxEnablePeerAccess(other.context, 0);
        return code == 0 or code == already;
    }
    /// From another card's memory, when both have nothing left to do; it is
    /// there when this returns.
    fn take(c: *Card, to: u64, other: *const Card, from: u64, bytes: u64) Error!void {
        try c.here();
        if (c.device == other.device) {
            try c.check("cuMemcpyDtoD", c.driver.cuMemcpyDtoD_v2(to, from, bytes));
        } else try c.check("cuMemcpyPeer", c.driver.cuMemcpyPeer(to, c.context, from, other.context, bytes));
        try c.wait();
    }
    pub fn each(c: *Card, kernel: kernels.Kernel, items: usize, args: Args) Error!void {
        try c.start(@tagName(kernel), c.functions[@backingInt(kernel)], (items + kernels.block - 1) / kernels.block, kernels.block, items, args);
    }
    pub fn team(c: *Card, which: kernels.Team, args: Args) Error!void {
        const blocks = switch (which) {
            inline else => |w| @field(kernels.teams, @tagName(w)).blocks(args),
        };
        try c.start(@tagName(which), c.functions[kernel_count + @as(usize, @backingInt(which))], blocks, kernels.threads, 0, args);
    }
    pub fn start(c: *Card, name: []const u8, function: ?*anyopaque, blocks: usize, threads: u32, items: usize, args: Args) Error!void {
        if (c.times) |t| t.mark(c, name);
        var a = args;
        var n: u32 = @intCast(items);
        var list: [a.p.len + a.n.len + a.f.len + 1]?*const anyopaque = undefined;
        for (&a.p, list[0..a.p.len]) |*x, *to| to.* = x;
        for (&a.n, list[a.p.len..][0..a.n.len]) |*x, *to| to.* = x;
        for (&a.f, list[a.p.len + a.n.len ..][0..a.f.len]) |*x, *to| to.* = x;
        list[list.len - 1] = &n;
        try c.check(name, c.driver.cuLaunchKernel(function, @intCast(blocks), 1, 1, threads, 1, 1, 0, null, &list, null));
    }
};

pub fn argsOf(p: anytype, n: anytype, f: f32) Args {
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
    /// Q4_K whose blocks of 256 each have one scale and one offset, which then
    /// lies as `weave` of card_serve.sig leaves it; looked for only with
    /// `Plan.serve`.
    even: bool = false,
    /// NVFP4, which lies as `weave` of card_four.sig leaves it, and the number
    /// that all of it is multiplied with.
    four: bool = false,
    scale: f32 = 1,

    fn line(h: *const Held) usize {
        return kernels.lineBytes(h.kind, h.in);
    }
};
/// Whether the 8 scales of each Q4_K block are alike, and its 8 offsets.
pub fn isEven(blocks: []const u8) bool {
    var i: usize = 0;
    while (i < blocks.len) : (i += 144) {
        // 6 bits each: of 4 all, and the lower and upper ones of 4 more.
        const b = blocks[i + 4 ..][0..12];
        const scale = b[0] & 63;
        const less = b[4] & 63;
        const wanted = [3]u8{ scale | ((scale >> 4) << 6), less | ((less >> 4) << 6), (scale & 15) | ((less & 15) << 4) };
        for (wanted, 0..) |x, n| if (!std.mem.eql(u8, b[n * 4 ..][0..4], &@as([4]u8, @splat(x)))) return false;
    }
    return true;
}
/// Puts Q4_K where `Even` of card_serve.sig reads it.
/// Rows of NVFP4, as card_four.sig wants them.
const Fours = struct {
    const four = @import("card_four.sig");
    from: *const Woven.Rows,
    in: usize,
    first: usize,
    count: usize,
    to: []u8,
    pub fn run(l: *const Fours, part: usize) void {
        var some: [four.columns][]const u8 = undefined;
        const count = @min(four.columns, l.count - part * four.columns);
        for (some[0..count], l.first + part * four.columns..) |*row, i| row.* = l.from.of(i, l.in);
        const each = four.wovenBytes(l.in, four.columns);
        four.weave(some[0..count], l.in, l.to[part * each ..][0..each]);
    }
};
pub const Woven = struct {
    const serve = @import("card_serve.sig");
    const group = serve.even_columns;
    /// Rows of a matrix in a file, one after the other.
    pub const Rows = struct {
        bytes: []const u8,
        /// From one row to the next, and the part of each that is meant.
        line: usize,
        fn of(r: *const Rows, i: usize, in: usize) []const u8 {
            return r.bytes[i * r.line ..][0 .. in / 256 * 144];
        }
    };
    const Check = struct {
        const step = 64;
        from: *const Rows,
        in: usize,
        out: usize,
        even: *std.atomic.Value(bool),
        pub fn run(l: *const Check, part: usize) void {
            for (part * step..@min(l.out, (part + 1) * step)) |i| {
                if (!l.even.load(.monotonic)) return;
                if (!isEven(l.from.of(i, l.in))) l.even.store(false, .monotonic);
            }
        }
    };
    const Put = struct {
        from: *const Rows,
        in: usize,
        first: usize,
        count: usize,
        to: []u8,
        pub fn run(l: *const Put, part: usize) void {
            var some: [group][]const u8 = undefined;
            const count = @min(group, l.count - part * group);
            for (some[0..count], l.first + part * group..) |*row, i| row.* = l.from.of(i, l.in);
            const each = bytes(l.in, group);
            serve.weave(some[0..count], l.in, l.to[part * each ..][0..each]);
        }
    };
    pub fn bytes(in: usize, out: usize) usize {
        return serve.wovenBytes(in, out);
    }
    /// Whether it can lie so, in the room that it has otherwise.
    pub fn fits(from: Rows, in: usize, out: usize, pool: *Pool) bool {
        if (in % 256 != 0 or bytes(in, out) > out * (in / 256 * 144)) return false;
        var even: std.atomic.Value(bool) = .init(true);
        const check: Check = .{ .from = &from, .in = in, .out = out, .even = &even };
        pool.each((out + Check.step - 1) / Check.step, &check);
        return even.load(.monotonic);
    }
    /// Rows that fit into a room of so many bytes: whole groups.
    pub fn rowsAt(in: usize, room: usize) usize {
        return @max(1, room / bytes(in, group)) * group;
    }
    /// `count` rows from `first` on, which begin a group.
    pub fn lay(from: Rows, in: usize, first: usize, count: usize, pool: *Pool, room: []u8) []const u8 {
        const put: Put = .{ .from = &from, .in = in, .first = first, .count = count, .to = room };
        pool.each((count + group - 1) / group, &put);
        return room[0..bytes(in, count)];
    }
};
test isEven {
    var b: [288]u8 = @splat(0);
    try std.testing.expect(isEven(&b));
    // 37 and 21.
    for (0..2) |i| b[i * 144 + 4 ..][0..12].* = .{ 165, 165, 165, 165, 85, 85, 85, 85, 85, 85, 85, 85 };
    try std.testing.expect(isEven(&b));
    b[144 + 9] ^= 1;
    try std.testing.expect(!isEven(&b));
}
/// The piece that a card has of every layer: heads with the keys and values
/// they look at, and a run of the numbers between the matrices of the forward
/// part; and its run of the scores. Matrices that make these are cut into
/// rows, those that take them into columns, so that what the cards give has
/// to be added. All of it when the card has whole layers.
pub const Cut = struct {
    index: usize = 0,
    count: usize = 1,
    first_group: usize = 0,
    groups: usize,
    first_head: usize = 0,
    heads: usize,
    first_inner: usize = 0,
    inner: usize,
    first_word: usize = 0,
    words: usize,

    pub fn whole(m: *const model.Model) Cut {
        return .{ .groups = m.groups, .heads = m.heads, .inner = m.inner, .words = m.vocabulary };
    }
    /// Piece `index` of as many as there are shares, near them. Null when
    /// one of them would get nothing.
    pub fn of(m: *const model.Model, index: usize, shares: []const f32) ?Cut {
        // Packed weights can only be cut between their blocks.
        var o: usize = 1;
        var down: usize = 1;
        for (m.layers) |*l| {
            o = @max(o, l.o.type.blockLen());
            for (l.o.added) |*a| o = @max(o, a.down.type.blockLen());
            down = @max(down, l.down.type.blockLen());
            for (l.down.added) |*a| down = @max(down, a.down.type.blockLen());
        }
        const each = m.heads / m.groups;
        // Groups that make whole blocks together.
        var step: usize = 1;
        while (step < m.groups and (step * each * m.head) % o != 0) step += 1;
        const groups = run(m.groups, step, index, shares) orelse return null;
        const inner = run(m.inner, @max(64, down), index, shares) orelse return null;
        const words = run(m.vocabulary, 16, index, shares) orelse return null;
        return .{
            .index = index,
            .count = shares.len,
            .first_group = groups[0],
            .groups = groups[1],
            .first_head = groups[0] * each,
            .heads = groups[1] * each,
            .first_inner = inner[0],
            .inner = inner[1],
            .first_word = words[0],
            .words = words[1],
        };
    }
    /// Where piece `index` of `all` begins and how long it is. Pieces are
    /// whole steps, but the last, which has what is left. Each has a step.
    pub fn run(all: usize, step: usize, index: usize, shares: []const f32) ?[2]usize {
        const steps = all / step;
        if (steps < shares.len) return null;
        var sum: f64 = 0;
        for (shares) |x| sum += x;
        var before: f64 = 0;
        var from: usize = 0;
        for (shares, 0..) |x, i| {
            before += x;
            const goal: usize = if (sum > 0) @intFromFloat(@round(@as(f64, @floatFromInt(steps)) * before / sum)) else 0;
            const end = std.math.clamp(goal, from + 1, steps - (shares.len - 1 - i));
            const last = i + 1 == shares.len;
            if (i == index) return .{ from * step, (if (last) all else end * step) - from * step };
            from = end;
        }
        unreachable;
    }
};
/// A piece of a matrix: a run of its rows, and of each a run of numbers that
/// begins where a block does.
const Slice = struct {
    w: *const model.Matrix,
    first: usize = 0,
    out: usize,
    from: usize = 0,
    in: usize,

    fn all(w: *const model.Matrix) Slice {
        return .{ .w = w, .out = w.out, .in = w.in };
    }
    fn rows(w: *const model.Matrix, first: usize, count: usize) Slice {
        return .{ .w = w, .first = first, .out = count, .in = w.in };
    }
    fn columns(w: *const model.Matrix, from: usize, count: usize) Slice {
        return .{ .w = w, .out = w.out, .from = from, .in = count };
    }
    /// The same piece of what an adapter adds. When the columns are cut, each
    /// card opens its own part of the narrow product, and the sum is right
    /// all the same.
    fn downOf(s: *const Slice, a: *const model.Added) Slice {
        return .{ .w = &a.down, .out = a.down.out, .from = s.from, .in = s.in };
    }
    fn upOf(s: *const Slice, a: *const model.Added) Slice {
        return .{ .w = &a.up, .first = s.first, .out = s.out, .in = a.up.in };
    }
    /// Bytes of the file.
    fn rowBytes(s: *const Slice) usize {
        return if (s.in == s.w.in) s.w.rowBytes() else s.w.rowBytes() * s.in / s.w.in;
    }
    fn row(s: *const Slice, i: usize) []const u8 {
        const whole = s.w.row(s.first + i);
        return whole[whole.len * s.from / @max(1, s.w.in) ..][0..s.rowBytes()];
    }
    /// All of them, for `Woven`.
    fn rowsOf(s: *const Slice) Woven.Rows {
        const line = s.w.rowBytes();
        return .{ .bytes = s.w.bytes[s.first * line + line * s.from / @max(1, s.w.in) ..], .line = line };
    }
    fn fileBytes(s: *const Slice) u64 {
        return if (s.w.out == 0) 0 else @as(u64, s.out) * s.rowBytes();
    }
    /// Bytes on the card.
    fn bytes(s: *const Slice) u64 {
        if (s.w.type == .nvfp4) return Part.aligned(Fours.four.wovenBytes(s.in, s.out));
        return if (s.w.out == 0) 0 else Part.aligned(@as(u64, s.out) * kernels.lineBytes(kindOf(s.w.type), s.in));
    }
};
/// What an adapter adds; see `model.Added`.
const Pair = struct { adapter: usize, down: Held, up: Held, scale: f32 };
/// How a type lies on the card. Rare ones are opened to halves.
pub fn kindOf(t: model.Type) kernels.Kind {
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
    attention_gate: Held,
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

/// What a card has to be watched with (see look.sig): kernels, rooms and
/// events that the driver writes the time to. Nothing before somebody looks.
const Watch = struct {
    look: ?*Look = null,
    tried: bool = false,
    module: ?*anyopaque = null,
    each: [std.enums.values(watching.Kernel).len]?*anyopaque = undefined,
    team: [std.enums.values(watching.Team).len]?*anyopaque = undefined,
    /// What was found out about each layer, the shares of each head, and
    /// their mean.
    memory: u64 = 0,
    shares: u64 = 0,
    means: u64 = 0,
    events: [most_events]?*anyopaque = @splat(null),
    /// What begins at each.
    marks: [most_events]struct { layer: u8, op: Op } = undefined,
    count: usize = 0,

    const most_events = 5 * @import("look.sig").most_layers + 8;

    /// Takes what it needs; what can not be had is not reported.
    fn open(w: *Watch, p: *Part, look: *const Look) void {
        if (w.tried) return;
        w.tried = true;
        const c = &p.card;
        const d = &c.driver;
        const code = c.code;
        const call = c.call;
        defer {
            c.code = code;
            c.call = call;
        }
        if (d.cuModuleLoadDataEx(&w.module, @embedFile("card_look.ptx"), 0, &.{}, &.{}) != 0) {
            w.module = null;
            return std.log.warn("the kernels that watch the model can not be loaded", .{});
        }
        inline for (comptime std.enums.values(watching.Kernel), &w.each) |k, *to| if (d.cuModuleGetFunction(to, w.module, "decoder_" ++ @tagName(k)) != 0) return;
        inline for (comptime std.enums.values(watching.Team), &w.team) |k, *to| if (d.cuModuleGetFunction(to, w.module, "decoder_" ++ @tagName(k)) != 0) return;
        const all = Part.aligned(4 * p.layers.len * look.form.layer(p.lines));
        const shares = Part.aligned(4 * p.cut.heads * p.plan.context);
        if (d.cuMemAlloc_v2(&w.memory, all + shares + 4 * p.plan.context) != 0) {
            w.memory = 0;
            return std.log.warn("the graphics card has no room to watch the model", .{});
        }
        w.shares = w.memory + all;
        w.means = w.shares + shares;
    }
    fn close(w: *Watch, d: *const Driver) void {
        for (w.events) |x| if (x) |event| {
            _ = d.cuEventDestroy_v2(event);
        };
        if (w.memory != 0) _ = d.cuMemFree_v2(w.memory);
        if (w.module) |m| _ = d.cuModuleUnload(m);
        w.* = .{};
    }
};

pub const Part = struct {
    card: Card = .{},
    watch: Watch = .{},
    /// Null until it has its layers.
    m: ?*const model.Model = null,
    /// The first of its layers.
    first: usize = 0,
    layers: []Layer = &.{},
    /// It ends the model and has the output matrix.
    last: bool = true,
    /// As `Wish` has it.
    share: f32 = 0,
    /// What it has of each of its layers.
    cut: Cut = undefined,
    norm: u64 = 0,
    out: Held = .{},
    plan: decoder.Plan = .{ .context = 0 },
    /// Tokens read at once, and those that need not be a prompt's.
    batch: usize = 0,
    lines: usize = 0,
    /// Numbers of a row of keys as it lies in memory.
    line: usize = 0,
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
    /// What it has beside when it serves many at once.
    rounds: Rounds = .{},
    /// What the conversations share, see `Plan.shared`.
    book: Book = .{},
    /// Some of the matrices lie as `Held.even` says: all passes go through the
    /// tensor cores.
    woven: bool = false,
    /// All of them do, and nothing else is in the way: what lies between two
    /// products is then one kernel. `owed`: the norm of what a part of a layer
    /// gave, which the next of them does; `ready`: whose rows are bytes now.
    /// `plain`: it could be so, when nobody looks at what lies between.
    smooth: bool = false,
    plain: bool = false,
    owed: u64 = 0,
    ready: u64 = 0,
    /// The next rows are for NVFP4.
    four_next: bool = false,
    /// What the next products give is stored as bf16.
    halves: bool = false,
    /// A drafter that is given what goes into some of the layers.
    drafter: ?*Drafter = null,
    /// What another card gave for the same rows, when the cards add up what
    /// they gave among themselves.
    theirs: u64 = 0,

    const staging_bytes = 16 << 20;
    pub const staging = staging_bytes;

    fn aligned(bytes: u64) u64 {
        return std.mem.alignForward(u64, bytes, 256);
    }
    /// The piece of a layer's matrix that this card has.
    fn slice(p: *const Part, m: *const model.Model, comptime name: []const u8, w: *const model.Matrix) Slice {
        const c = &p.cut;
        const eq = std.mem.eql;
        if (w.out == 0 or c.count == 1) return .all(w);
        // Where all heads are normed together each card needs them all.
        const together = m.family.norms_after;
        if (comptime eq(u8, name, "attention_gate")) return .rows(w, c.first_head * m.head, c.heads * m.head);
        if (comptime eq(u8, name, "q")) return if (together) .all(w) else .rows(w, c.first_head * m.head, c.heads * m.head);
        if (comptime eq(u8, name, "k")) return if (together) .all(w) else .rows(w, c.first_group * m.head, c.groups * m.head);
        if (comptime eq(u8, name, "v")) return .rows(w, c.first_group * m.head, c.groups * m.head);
        if (comptime eq(u8, name, "o")) return .columns(w, c.first_head * m.head, c.heads * m.head);
        if (comptime eq(u8, name, "gate") or eq(u8, name, "up")) return .rows(w, c.first_inner, c.inner);
        if (comptime eq(u8, name, "down")) return .columns(w, c.first_inner, c.inner);
        return .all(w);
    }
    fn outSlice(p: *const Part, m: *const model.Model) Slice {
        return .rows(&m.out, p.cut.first_word, p.cut.words);
    }
    /// Numbers of a row of q and of k as this card makes them.
    fn asked(p: *const Part, m: *const model.Model) [2]usize {
        const all = p.cut.count > 1 and m.family.norms_after;
        return .{ m.head * if (all) m.heads else p.cut.heads, m.head * if (all) m.groups else p.cut.groups };
    }
    pub fn layerBytes(p: *const Part, m: *const model.Model, index: usize) u64 {
        const l: *const model.Layer = &m.layers[index];
        const without = decoder.expertsHere(m, p.plan, index);
        var all: u64 = if (p.plan.shared) 0 else aligned(p.plan.slots * p.shapeOf(m, index).slotBytes());
        inline for (@typeInfo(model.Layer).@"struct".field_names) |name| {
            const x = &@field(l, name);
            if (@TypeOf(x) == *const model.Matrix) {
                if (!(model.ofExperts(name) and without)) {
                    const piece = p.slice(m, name, x);
                    all += piece.bytes();
                    for (x.added) |*a| all += piece.downOf(a).bytes() + piece.upOf(a).bytes();
                }
            } else all += aligned(4 * x.len);
        }
        return all;
    }

    /// How the memory of a layer lies here.
    fn shapeOf(p: *const Part, m: *const model.Model, layer: usize) kept.Shape {
        return .of(p.plan.kind, m.head, p.cut.groups, decoder.placesOf(m, p.plan, layer));
    }

    /// Bytes of the memory of what was read, of its layers.
    pub fn cacheBytes(p: *const Part) u64 {
        const m = p.m orelse return 0;
        var all: u64 = 0;
        for (p.first..p.first + p.layers.len) |i| all += p.plan.slots * p.shapeOf(m, i).slotBytes();
        return all;
    }

    /// Whether the kernels can run this model.
    pub fn knows(m: *const model.Model, plan: decoder.Plan) bool {
        // The gate multiplies whole lines, which have to be full of heads.
        if (m.family.gated and m.head % 64 != 0) return false;
        return kept.Shape.of(plan.kind, m.head, m.groups, plan.context).size <= 512 and m.width % 4 == 0 and m.head % 4 == 0;
    }
    pub fn begin(p: *Part, m: *const model.Model, plan: decoder.Plan) void {
        p.* = .{};
        p.plan = plan;
        p.lines = decoder.Decoder.linesOf(plan);
        p.batch = @max(@min(plan.batch, batch), p.lines);
        p.cutTo(m, .whole(m));
        for (m.layers) |*l| inline for (@typeInfo(Layer).@"struct".field_names) |name| {
            if (@FieldType(Layer, name) == Held) for (@field(l, name).added) |*a| {
                p.rank = @max(p.rank, kernels.lineOf(a.down.out));
                p.large = @max(p.large, kernels.lineOf(a.up.out));
            };
        };
    }
    /// Before it takes memory.
    pub fn cutTo(p: *Part, m: *const model.Model, cut: Cut) void {
        p.cut = cut;
        p.line = kept.Shape.of(p.plan.kind, m.head, cut.groups, p.plan.context).size;
    }
    /// Bytes it takes beside its layers.
    pub fn fixed(p: *Part, m: *const model.Model) u64 {
        p.used = 0;
        return p.buffers(m) + if (p.last) p.outSlice(m).bytes() + aligned(4 * m.width) else 0;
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
        const wide = kernels.lineOf(p.cut.heads * m.head);
        const q_line = kernels.lineOf(p.asked(m)[0]);
        const k_line = kernels.lineOf(p.asked(m)[1]);
        const used = p.usedOf(m);
        const inner = @max(@max(kernels.lineOf(p.cut.inner), used * kernels.lineOf(m.expert_inner)), if (m.family.gated) wide else 0);
        const n = p.batch;
        const loose = if (p.plan.kind == .f16) 0 else 2 * n * p.cut.groups * p.line;
        const beside = Rounds.sizes(p.plan, p.lines, p.last);
        const list = .{
            .{ &p.rounds.few, beside.few },
            .{ &p.rounds.heat, beside.heat },
            .{ &p.rounds.spans, beside.spans },
            .{ &p.rounds.runs, beside.runs },
            .{ &p.rounds.parts, beside.parts },
            .{ &p.x, 4 * n * width },
            .{ &p.fresh, 4 * n * width },
            .{ &p.theirs, if (p.cut.count > 1) 4 * n * width else 0 },
            .{ &p.q, 4 * n * q_line },
            .{ &p.k, 4 * n * k_line },
            .{ &p.v, 4 * n * k_line },
            .{ &p.heads, 2 * n * p.cut.heads * p.line },
            .{ &p.loose[0], loose },
            .{ &p.loose[1], loose },
            .{ &p.gate, 4 * n * inner },
            .{ &p.up, 4 * n * inner },
            .{ &p.turns, 2 * 4 * n * m.head },
            .{ &p.rows, 8 * n },
            .{ &p.scores, if (p.last) 4 * p.lines * p.cut.words else 0 },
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
        var all: u64 = if (p.last) p.outSlice(m).fileBytes() else 0;
        for (m.layers[p.first..][0..p.layers.len], p.first..) |*l, i| inline for (@typeInfo(Layer).@"struct".field_names) |name| {
            if (@FieldType(Layer, name) == Held) {
                if (!(model.ofExperts(name) and decoder.expertsHere(m, p.plan, i))) {
                    const w = &@field(l, name);
                    const piece = p.slice(m, name, w);
                    all += piece.fileBytes();
                    for (w.added) |*a| all += piece.downOf(a).fileBytes() + piece.upOf(a).fileBytes();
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
        if (p.plan.serve) try p.rounds.open(&p.card);
        try p.card.zero(p.card.memory, p.used);
        var held: u64 = 0;
        if (p.plan.shared) {
            for (p.first..p.first + p.layers.len) |i| held += p.plan.slots * p.shapeOf(m, i).slotBytes();
            try p.book.reserve(&p.card, held);
            held = 0;
        }
        const ones: [batch]f32 = @splat(1);
        try p.card.put(p.shares + 4 * p.batch * adapter.most, std.mem.sliceAsBytes(ones[0..@min(batch, p.batch)]));
        p.pair_count = 0;
        if (p.last) {
            p.norm = try p.vector(m.norm);
            p.out = try p.matrix(p.outSlice(m), &.{}, pool, room, progress);
        }
        for (m.layers[p.first..][0..p.layers.len], p.layers, p.first..) |*from, *to, i| {
            const without = decoder.expertsHere(m, p.plan, i);
            to.* = .{
                .q = try p.matrix(p.slice(m, "q", &from.q), p.biasOf(m, 0, from.q_bias), pool, room, progress),
                .k = try p.matrix(p.slice(m, "k", &from.k), p.biasOf(m, 1, from.k_bias), pool, room, progress),
                .v = try p.matrix(p.slice(m, "v", &from.v), p.biasOf(m, 2, from.v_bias), pool, room, progress),
                .o = try p.matrix(p.slice(m, "o", &from.o), if (p.cut.index == 0) from.o_bias else &.{}, pool, room, progress),
                .attention_gate = try p.matrix(p.slice(m, "attention_gate", &from.attention_gate), &.{}, pool, room, progress),
                .gate = if (without) .{} else try p.matrix(p.slice(m, "gate", &from.gate), &.{}, pool, room, progress),
                .up = if (without) .{} else try p.matrix(p.slice(m, "up", &from.up), &.{}, pool, room, progress),
                .down = if (without) .{} else try p.matrix(p.slice(m, "down", &from.down), &.{}, pool, room, progress),
                .router = if (without) .{} else try p.matrix(p.slice(m, "router", &from.router), &.{}, pool, room, progress),
                .shared_gate = if (without) .{} else try p.matrix(p.slice(m, "shared_gate", &from.shared_gate), &.{}, pool, room, progress),
                .shared_up = if (without) .{} else try p.matrix(p.slice(m, "shared_up", &from.shared_up), &.{}, pool, room, progress),
                .shared_down = if (without) .{} else try p.matrix(p.slice(m, "shared_down", &from.shared_down), &.{}, pool, room, progress),
                .shared_router = if (without) .{} else try p.matrix(p.slice(m, "shared_router", &from.shared_router), &.{}, pool, room, progress),
                .attention_norm = try p.vector(from.attention_norm),
                .forward_norm = try p.vector(from.forward_norm),
                .after_attention = try p.vector(from.after_attention),
                .after_forward = try p.vector(from.after_forward),
                .q_norm = try p.vector(from.q_norm),
                .k_norm = try p.vector(from.k_norm),
                .memory = if (p.plan.shared) p.book.base + held else p.hold(p.plan.slots * p.shapeOf(m, i).slotBytes()),
            };
            held += p.plan.slots * p.shapeOf(m, i).slotBytes();
        }
        p.plain = p.canBeSmooth();
        if (p.woven and !p.plain) std.log.info("what lies between two products takes several kernels for this model", .{});
    }
    fn canBeSmooth(p: *const Part) bool {
        const m = p.m.?;
        const width = kernels.lineOf(m.width);
        const wide = kernels.lineOf(p.cut.heads * m.head);
        const inner = kernels.lineOf(p.cut.inner);
        if (!p.woven or !p.last or p.first != 0 or p.cut.count != 1 or p.pairs.len > 0 or m.experts > 0) return false;
        if (!p.out.even or p.norm == 0 or m.width != width or width > Rounds.widest) return false;
        for ([_]usize{ width, wide, inner }) |in| if (!Rounds.holds(in, p.batch)) return false;
        for (p.layers) |*l| {
            for ([_]*const Held{ &l.q, &l.k, &l.v, &l.o }) |h| if (!h.even) return false;
            for ([_]*const Held{ &l.gate, &l.up, &l.down }) |h| if (!h.even and !h.four) return false;
            if (l.gate.four != l.up.four) return false;
            if (l.attention_gate.out > 0 and !l.attention_gate.even) return false;
            if (l.attention_norm == 0 or l.forward_norm == 0) return false;
        }
        return true;
    }
    /// What is added to the rows of q, k or v that this card makes.
    fn biasOf(p: *const Part, m: *const model.Model, comptime which: usize, bias: model.Vector) model.Vector {
        if (bias.len == 0) return bias;
        const l = &m.layers[0];
        const s = p.slice(m, ([_][]const u8{ "q", "k", "v" })[which], ([_]*const model.Matrix{ &l.q, &l.k, &l.v })[which]);
        return bias[s.first..][0..s.out];
    }
    fn vector(p: *Part, x: model.Vector) Error!u64 {
        if (x.len == 0) return 0;
        const to = p.hold(4 * x.len);
        try p.card.put(to, std.mem.sliceAsBytes(x));
        return to;
    }
    fn matrix(p: *Part, from: Slice, bias: model.Vector, pool: *Pool, room: []u8, progress: anytype) !Held {
        const w = from.w;
        if (w.out == 0) return .{};
        var h: Held = .{ .at = p.hold(from.bytes()), .kind = kindOf(w.type), .out = from.out, .in = from.in, .bias = try p.vector(bias) };
        const line = h.line();
        const rows = @max(1, staging_bytes / line);
        // (the matrices of experts are cut by other kernels)
        if (p.rounds.on() and h.kind == .q4_k and h.bias == 0 and p.m.?.experts == 0) h.even = Woven.fits(from.rowsOf(), h.in, h.out, pool);
        h.four = w.type == .nvfp4;
        h.scale = w.scale;
        if (h.four and (p.rounds.fours == null or p.m.?.experts > 0 or h.in % 256 != 0)) {
            std.log.err("weights of NVFP4 need a server (--serve) on a card of the GeForce RTX 50 series", .{});
            return error.CardFailed;
        }
        p.woven = p.woven or h.even or h.four;
        var i: usize = 0;
        if (h.four) {
            const each = Fours.four.wovenBytes(h.in, Fours.four.columns);
            const most = @max(1, room.len / each) * Fours.four.columns;
            const all = from.rowsOf();
            while (i < h.out) : (i += most) {
                const some = @min(most, h.out - i);
                const put_it: Fours = .{ .from = &all, .in = h.in, .first = i, .count = some, .to = room };
                pool.each((some + Fours.four.columns - 1) / Fours.four.columns, &put_it);
                try p.card.put(h.at + Fours.four.wovenBytes(h.in, i), room[0..Fours.four.wovenBytes(h.in, some)]);
                try progress.more(some * from.rowBytes());
            }
        }
        if (h.even) while (i < h.out) : (i += Woven.rowsAt(h.in, room.len)) {
            const some = @min(Woven.rowsAt(h.in, room.len), h.out - i);
            try p.card.put(h.at + Woven.bytes(h.in, i), Woven.lay(from.rowsOf(), h.in, i, some, pool, room));
            try progress.more(some * from.rowBytes());
        };
        while (i < h.out) : (i += rows) {
            const some = @min(rows, h.out - i);
            // This part and the one after it, while this one is worked on.
            pages.soon(w.bytes[w.rowBytes() * (from.first + i) ..][0 .. w.rowBytes() * @min(2 * rows, h.out - i)]);
            const lay: Lay = .{ .from = from, .kind = h.kind, .first = i, .count = some, .line = line, .to = room };
            pool.each((some + Lay.step - 1) / Lay.step, &lay);
            try p.card.put(h.at + i * line, room[0 .. some * line]);
            try progress.more(some * from.rowBytes());
        }
        const first = p.pair_count;
        p.pair_count += w.added.len;
        h.added = p.pairs[first..p.pair_count];
        for (w.added, p.pairs[first..p.pair_count]) |*a, *to| to.* = .{
            .adapter = a.adapter,
            .scale = a.scale,
            .down = try p.matrix(from.downOf(a), &.{}, pool, room, progress),
            .up = try p.matrix(from.upOf(a), &.{}, pool, room, progress),
        };
        return h;
    }
    /// Puts rows of the file as the kernels want them.
    const Lay = struct {
        const step = 16;
        from: Slice,
        kind: kernels.Kind,
        first: usize,
        count: usize,
        line: usize,
        to: []u8,

        pub fn run(l: *const Lay, part: usize) void {
            for (part * step..@min(l.count, (part + 1) * step)) |i| {
                layRow(l.kind, l.from.w.type, l.from.row(l.first + i), l.from.in, l.to[i * l.line ..][0..l.line]);
            }
        }
    };

    /// Bytes of a group's memory, for the disk and back; `layer` counts from
    /// the model's first, `group` those that this card has.
    pub fn take(p: *Part, layer: usize, slot: usize, group: usize, at: usize, to: []u8) Error!void {
        try p.card.here();
        try p.card.get(to, p.placed(layer, slot, group) + at);
    }
    pub fn put(p: *Part, layer: usize, slot: usize, group: usize, at: usize, from: []const u8) Error!void {
        try p.card.here();
        try p.card.put(p.placed(layer, slot, group) + at, from);
    }
    const Ranges = struct {
        p: *const Part,
        slot: usize,
        old: usize,
        new: usize,
        layer: usize,
        group: usize = 0,
        part: usize = 0,
        /// The pieces of the next range of the memory that this slot has.
        fn next(r: *Ranges) ?[2]usize {
            const p = r.p;
            if (r.layer == p.first + p.layers.len) return null;
            const shape = p.shapeOf(p.m.?, r.layer);
            const from = p.placed(r.layer, r.slot, r.group) - p.book.base + if (r.part == 1) shape.places * shape.rowBytes() else 0;
            const line = if (r.part == 1) shape.scaleBytes() else shape.rowBytes();
            const run = Book.more(p.book.piece, from, @min(r.old, shape.places) * line, @min(r.new, shape.places) * line);
            r.part += 1;
            if (r.part == 2 or shape.scaleBytes() == 0) {
                r.part = 0;
                r.group += 1;
            }
            if (r.group == 2 * p.cut.groups) {
                r.group = 0;
                r.layer += 1;
            }
            return run;
        }
    };
    fn ranges(p: *const Part, slot: usize, old: usize, new: usize) Ranges {
        return .{ .p = p, .slot = slot, .old = old, .new = new, .layer = p.first };
    }
    /// Pieces of the shared memory that a conversation lacks to have `end`
    /// places.
    pub fn lacks(p: *const Part, slot: usize, end: usize) usize {
        if (!p.book.on or end <= p.book.grown[slot]) return 0;
        var n: usize = 0;
        var it = p.ranges(slot, p.book.grown[slot], end);
        while (it.next()) |run| n += p.book.lacking(run);
        return n;
    }
    pub fn grow(p: *Part, slot: usize, end: usize) Error!void {
        if (!p.book.on or end <= p.book.grown[slot]) return;
        try p.card.here();
        var it = p.ranges(slot, p.book.grown[slot], end);
        while (it.next()) |run| try p.book.give(run);
        p.book.grown[slot] = end;
    }
    /// Gives back what is behind the first `end` places.
    pub fn shrink(p: *Part, slot: usize, end: usize) Error!void {
        if (!p.book.on or end >= p.book.grown[slot]) return;
        try p.card.here();
        // A pass that is still on its way may write there.
        try p.card.wait();
        var it = p.ranges(slot, end, p.book.grown[slot]);
        while (it.next()) |run| try p.book.take(run);
        p.book.grown[slot] = end;
    }
    fn placed(p: *const Part, layer: usize, slot: usize, group: usize) u64 {
        const shape = p.shapeOf(p.m.?, layer);
        return p.layers[layer - p.first].memory + slot * shape.slotBytes() + group * shape.groupBytes();
    }

    /// Rows on their way through the layers.
    const Pass = struct {
        work: Work,
        ask: decoder.Ask,
        n: usize,
        /// How what goes into products is stored, and where.
        kind: u32,
        how: usize,
        /// Kinds of turns.
        tables: usize,
        /// What the last part of a layer gave: it is added where the next
        /// begins.
        given: u64 = 0,
        /// Whose layers' inputs are wanted on the host.
        taps: ?*const @import("head.sig").Taps = null,
    };
    /// Takes what stands in `x` (a row of numbers for each token) through the
    /// layers, with the cosines and sines of `turns`, whose second table
    /// begins `table_line` rows later. The scores go to `to`, or what the
    /// layers made of the tokens back to `x` for the next card. Meanwhile `x`
    /// is free for rows on their way to `host`, which has the experts that are
    /// not here.
    pub fn read(p: *Part, x: []f32, turns: []const [2]f32, table_line: usize, ask: decoder.Ask, strengths: []const decoder.Strengths, host: anytype, taps: ?*const @import("head.sig").Taps, stop: anytype, to: []f32) (error{Cancelled} || Error)!void {
        const m = p.m.?;
        const c = &p.card;
        var s = try p.start(x, turns, table_line, ask, strengths);
        s.taps = taps;
        p.beginLook(ask.look);
        defer p.watch.look = null;
        for (p.layers, p.first..) |*l, layer| {
            // The card is not far behind, so that a stop comes soon.
            if (ask.prompt and (layer - p.first) % 4 == 0) try c.wait();
            if (stop.now()) return error.Cancelled;
            p.mark(layer, .look_back);
            try p.attend(&s, l, layer);
            try p.after(&s, l.after_attention);
            p.mark(layer, if (m.layers[layer].router.out > 0) .pick else .work);
            if (decoder.expertsHere(m, p.plan, layer)) {
                try p.join(p.x, p.fresh, l.forward_norm, p.fresh, s.n, 0);
                p.mark(layer, .away);
                try p.fetch(x, p.fresh);
                host.experts(layer, x);
                try p.bring(p.fresh, x);
                p.mark(layer, .other);
            } else try p.forward(&s, l, layer);
            try p.after(&s, l.after_forward);
            s.given = p.fresh;
            try p.seen(&s, l, layer, true);
        }
        if (!p.last) {
            p.mark(0, .other);
            try p.join(p.x, s.given, 0, p.fresh, s.n, 0);
            try p.fetch(x, p.x);
            return p.endLook();
        }
        if (p.drafter) |drafter| try drafter.feed(ask.rows);
        if (ask.few) |*few| {
            // Pieces of prompts alone leave nothing to say.
            if (few.from == s.n) return p.endLook();
            const count = try p.score(&s, few.from);
            std.debug.assert(few.from + count == s.n);
            try p.rounds.likeliest(c, p.scores, p.cut.words, count, few, m.out_gain, m.out_cap);
            return p.endLook();
        }
        const from = firstScore(&s);
        var i = from;
        p.mark(m.layers.len, .word);
        while (i < s.n) : (i += p.lines) {
            const now = try p.score(&s, i);
            try c.get(std.mem.sliceAsBytes(to[(i - from) * m.vocabulary ..][0 .. now * m.vocabulary]), p.scores);
        }
        try p.endLook();
        if (stop.now()) return error.Cancelled;
    }
    /// What `Ask.few` asked for, once the pass is done, a line for each row.
    pub fn takeFew(p: *Part, to: []@import("card_rounds.sig").Few) Error!void {
        try p.card.here();
        if (to.len == 0) return p.card.wait();
        try p.card.get(std.mem.sliceAsBytes(to), p.rounds.few);
    }
    /// All scores of one of these rows. Before the next pass begins.
    pub fn takeScores(p: *Part, row: usize, to: []f32) Error!void {
        try p.card.here();
        try p.card.get(std.mem.sliceAsBytes(to), p.scores + 4 * row * p.cut.words);
    }
    /// The places from `first` to `end` of one conversation become those of
    /// another as well.
    pub fn copy(p: *Part, from: usize, to: usize, first: usize, end: usize) Error!void {
        const c = &p.card;
        try c.here();
        for (p.first..p.first + p.layers.len) |layer| {
            const shape = p.shapeOf(p.m.?, layer);
            // A ring has only the last of them.
            const oldest = @max(first, end -| shape.places);
            for (0..2 * p.cut.groups) |group| for (shape.runs(oldest, end)) |run| if (run.len > 0) {
                try c.check("cuMemcpyDtoD", c.driver.cuMemcpyDtoD_v2(p.placed(layer, to, group) + run.at, p.placed(layer, from, group) + run.at, run.len));
            };
        }
    }
    /// The same when each of `parts` has a piece of every layer: what they
    /// gave is added twice in a layer. `room` is as long as `x`. All cards
    /// work at the same time, since what is started on one is not waited for
    /// before the others have theirs.
    pub fn readTogether(parts: []Part, direct: bool, room: []f32, x: []f32, turns: []const [2]f32, table_line: usize, ask: decoder.Ask, strengths: []const decoder.Strengths, taps: ?*const @import("head.sig").Taps, stop: anytype, to: []f32) (error{Cancelled} || Error)!void {
        const m = parts[0].m.?;
        var passes: [@import("cards.sig").most]Pass = undefined;
        for (parts, passes[0..parts.len]) |*p, *s| s.* = try p.start(x, turns, table_line, ask, strengths);
        // All have the same rows: the first one gives them.
        passes[0].taps = taps;
        const one = &parts[0];
        try one.card.here();
        one.beginLook(ask.look);
        defer one.watch.look = null;
        for (0..parts[0].layers.len) |i| {
            if (stop.now()) return error.Cancelled;
            for (parts, passes[0..parts.len]) |*p, *s| {
                try p.card.here();
                p.mark(p.first + i, .look_back);
                try p.attend(s, &p.layers[i], p.first + i);
            }
            try addUp(parts, direct, x, room);
            for (parts, passes[0..parts.len]) |*p, *s| {
                try p.card.here();
                try p.after(s, p.layers[i].after_attention);
                p.mark(p.first + i, .work);
                try p.forward(s, &p.layers[i], p.first + i);
            }
            try addUp(parts, direct, x, room);
            for (parts, passes[0..parts.len]) |*p, *s| {
                try p.card.here();
                try p.after(s, p.layers[i].after_forward);
                s.given = p.fresh;
                try p.seen(s, &p.layers[i], p.first + i, false);
            }
        }
        if (one.drafter) |drafter| try drafter.feed(ask.rows);
        const from = firstScore(&passes[0]);
        var i = from;
        while (i < ask.rows.len) : (i += parts[0].lines) {
            var now: usize = 0;
            for (parts, passes[0..parts.len]) |*p, *s| {
                try p.card.here();
                p.mark(m.layers.len, .word);
                now = try p.score(s, i);
            }
            for (parts) |*p| {
                try p.card.here();
                for (0..now) |k| try p.card.get(std.mem.sliceAsBytes(to[(i - from + k) * m.vocabulary + p.cut.first_word ..][0..p.cut.words]), p.scores + 4 * k * p.cut.words);
            }
        }
        try one.card.here();
        try one.endLook();
        if (stop.now()) return error.Cancelled;
    }

    /// From here on the time belongs to this step of a layer.
    fn mark(p: *Part, layer: usize, op: Op) void {
        const w = &p.watch;
        if (w.look == null or w.count == Watch.most_events) return;
        const d = &p.card.driver;
        const event = &w.events[w.count];
        if (event.* == null and d.cuEventCreate(event, 0) != 0) {
            event.* = null;
            return;
        }
        if (d.cuEventRecord(event.*, null) != 0) return;
        w.marks[w.count] = .{ .layer = @intCast(layer), .op = op };
        w.count += 1;
    }
    fn beginLook(p: *Part, look: ?*Look) void {
        const w = &p.watch;
        w.look = look;
        w.count = 0;
        w.open(p, look orelse return);
        p.mark(0, .other);
    }
    /// Kernels of card_look.sig.
    fn lookEach(p: *Part, kernel: watching.Kernel, items: usize, args: Args) Error!void {
        try p.card.start(@tagName(kernel), p.watch.each[@backingInt(kernel)], (items + kernels.block - 1) / kernels.block, kernels.block, items, args);
    }
    fn lookTeam(p: *Part, comptime which: watching.Team, args: Args) Error!void {
        try p.card.start(@tagName(which), p.watch.team[@backingInt(which)], @field(watching.teams, @tagName(which)).blocks(args), kernels.threads, 0, args);
    }
    fn lookAt(p: *const Part, look: *const Look, layer: usize, comptime what: anytype) u64 {
        return p.watch.memory + 4 * ((layer - p.first) * look.form.layer(look.n) + look.form.at(what, look.n));
    }
    /// After a layer: what it did with each row, as far as it still stands in
    /// the rooms. `backs`: this card has all heads.
    fn seen(p: *Part, s: *const Pass, l: *const Layer, layer: usize, backs: bool) Error!void {
        const w = &p.watch;
        const look = w.look orelse return;
        if (!look.whole or w.memory == 0) return;
        const m = p.m.?;
        const f = &look.form;
        p.mark(layer, .watching);
        var a = argsOf(.{ p.x, p.fresh, p.lookAt(look, layer, .squares) }, .{ kernels.lineOf(m.width), f.cells, f.each, m.width }, 0);
        a.f[1] = m.part_gain;
        try p.lookEach(.squares, s.n * f.cells, a);
        look.known[layer].squares = true;
        if (l.router.out > 0) {
            const pairs = s.n * m.experts_used;
            try p.lookEach(.copy, pairs, argsOf(.{ p.chosen, p.lookAt(look, layer, .chosen) }, .{}, 0));
            try p.lookEach(.copy, pairs, argsOf(.{ p.parts, p.lookAt(look, layer, .shares) }, .{}, 0));
            if (l.shared_router.out > 0) try p.lookEach(.copy, s.n, argsOf(.{ p.votes, p.lookAt(look, layer, .alone) }, .{}, 0));
            look.known[layer].experts = true;
        }
        if (!backs) return;
        const groups = p.cut.groups;
        const sees = if (m.near(layer)) m.window else 1 << 30;
        for (s.ask.rows, look.wanted[0..s.n], 0..) |row, wanted, i| if (wanted) {
            a = argsOf(.{ p.heads, l.memory, w.shares, 0, p.rows }, .{ s.n, i, p.line, p.cut.heads, m.heads / m.groups, p.plan.context, m.head, decoder.placesOf(m, p.plan, layer), 0, sees, 2 * groups }, m.score_scale);
            a.f[1] = m.attention_cap;
            switch (p.plan.kind) {
                inline else => |kind| try p.lookTeam(@field(watching.Team, "share_" ++ @tagName(kind)), a),
            }
            try p.lookTeam(.gather, argsOf(.{ w.shares, p.rows, p.lookAt(look, layer, .backs) + 4 * i * f.size(.backs), w.means }, .{ p.cut.heads, i, p.plan.context, form.partsOf(row.place + 1), sees }, 0));
        };
        look.known[layer].backs = true;
    }
    /// The router's scores, before others stand in their place.
    fn seenVotes(p: *Part, layer: usize, n: usize) Error!void {
        const look = p.watch.look orelse return;
        if (!look.whole or p.watch.memory == 0) return;
        p.mark(layer, .watching);
        try p.lookEach(.copy, n * p.m.?.experts, argsOf(.{ p.votes, p.lookAt(look, layer, .votes) }, .{}, 0));
    }
    /// Brings over what was found, once the card is done.
    fn endLook(p: *Part) Error!void {
        const w = &p.watch;
        const look = w.look orelse return;
        const c = &p.card;
        p.mark(0, .away);
        try c.wait();
        const start_ns = look.clock();
        if (w.count > 1) for (w.marks[0 .. w.count - 1], w.events[0 .. w.count - 1], w.events[1..w.count]) |of, from, to| {
            var ms: f32 = 0;
            if (c.driver.cuEventElapsedTime(&ms, from, to) == 0 and ms > 0) look.add(of.layer, of.op, @intFromFloat(ms * 1e6), true);
        };
        if (look.whole and w.memory != 0) {
            const each = 4 * look.form.layer(look.n);
            const m = p.m.?;
            // What the processor found out about its experts stays.
            const apart = m.experts > 0 and p.plan.experts_here > p.first;
            if (apart) {
                for (p.first..p.first + p.layers.len) |layer| {
                    try c.get(look.of(layer)[0..if (decoder.expertsHere(m, p.plan, layer)) 4 * look.form.at(.chosen, look.n) else each], p.lookAt(look, layer, .squares));
                }
            } else try c.get(look.data[p.first * each ..][0 .. p.layers.len * each], w.memory);
            for (m.layers[p.first..][0..p.layers.len], p.first..) |*l, layer| if (l.shared_router.out > 0 and !decoder.expertsHere(m, p.plan, layer)) for (0..look.n) |row| {
                look.alone(layer, row, 1 / (1 + @exp(-look.aloneOf(layer, row))));
            };
        }
        look.watching_ns += look.clock() -| start_ns;
    }
    /// The sum of what stands at `fresh` on each card goes there on all of
    /// them: the same bits, in the order of the cards, whichever way it
    /// takes.
    fn addUp(parts: []Part, direct: bool, x: []f32, room: []f32) Error!void {
        const one = &parts[0];
        const width = one.m.?.width;
        const n = x.len / width;
        if (direct) {
            const line = kernels.lineOf(width);
            const bytes = 4 * n * line;
            for (parts) |*p| {
                try p.card.here();
                try p.card.wait();
            }
            for (parts[1..]) |*p| {
                try one.card.take(one.theirs, &p.card, p.fresh, bytes);
                try one.card.each(.mix, n * line, argsOf(.{ one.theirs, one.fresh, one.fresh, one.shares + 4 * one.batch * adapter.most }, .{ line, 0 }, 1));
                try one.card.wait();
            }
            for (parts[1..]) |*p| try p.card.take(p.fresh, &one.card, one.fresh, bytes);
            return;
        }
        for (parts, 0..) |*p, i| {
            try p.card.here();
            const to = if (i == 0) x else room[0..x.len];
            try p.fetch(to, p.fresh);
            if (i > 0) for (x, to) |*sum, more| {
                sum.* += more;
            };
        }
        for (parts) |*p| {
            try p.card.here();
            try p.bring(p.fresh, x);
        }
    }
    /// Whether these cards can copy from each other.
    pub fn neighbours(parts: []Part) bool {
        for (parts[1..]) |*p| if (!parts[0].card.reaches(&p.card) or !p.card.reaches(&parts[0].card)) return false;
        return true;
    }

    fn start(p: *Part, x: []const f32, turns: []const [2]f32, table_line: usize, ask: decoder.Ask, strengths: []const decoder.Strengths) Error!Pass {
        const m = p.m.?;
        const c = &p.card;
        const n = ask.rows.len;
        const turned = m.turns[0].len;
        try c.here();
        p.owed = 0;
        p.ready = 0;
        p.four_next = false;
        p.halves = false;
        p.smooth = p.plain and ask.look == null and ask.pieces.len > 0;
        if (c.times) |t| try t.turn(c, n);
        // All that goes over does so before the first kernel: a copy to the
        // card waits for those that were started.
        if (p.rounds.on()) for (ask.pieces) |piece| if (!piece.prompt) try p.rounds.lay(c, ask.rows[piece.from..][0..piece.count]);
        if (ask.few) |few| if (p.last and few.heat.len > 0) try c.put(p.rounds.heat, std.mem.sliceAsBytes(few.heat));
        try p.bring(p.x, x);
        try c.put(p.rows, std.mem.sliceAsBytes(ask.rows));
        if (p.drafter) |drafter| if (p.last and p.cut.index == 0) try drafter.begin(ask.rows);
        const tables: usize = if (m.family.wide_every > 0) 2 else 1;
        for (0..tables) |i| try c.put(p.turns + 8 * i * p.batch * turned, std.mem.sliceAsBytes(turns[i * table_line * turned ..][0 .. n * turned]));
        const tensors = ask.prompt or ask.wide or p.woven;
        var work: Work = .{ .n = n, .prompt = tensors };
        if (p.pairs.len > 0) for (&work.wanted, 0..) |*wanted, i| {
            var shares: [batch]f32 = undefined;
            for (ask.rows, shares[0..n]) |row, *share| {
                share.* = strengths[row.slot][i];
                if (share.* != 0) wanted.* = true;
            }
            if (wanted.*) try c.put(p.shares + 4 * p.batch * i, std.mem.sliceAsBytes(shares[0..n]));
        };
        return .{
            .work = work,
            .ask = ask,
            .n = n,
            .kind = @backingInt(@as(kernels.Store, if (tensors) .bf16 else .f32)),
            .how = @intFromBool(tensors),
            .tables = tables,
        };
    }
    /// What the heads of this card read goes to `fresh`.
    fn attend(p: *Part, s: *const Pass, l: *const Layer, layer: usize) Error!void {
        const m = p.m.?;
        const c = &p.card;
        const ask = &s.ask;
        const n = s.n;
        const heads = p.cut.heads;
        const groups = p.cut.groups;
        const width = kernels.lineOf(m.width);
        const wide = kernels.lineOf(heads * m.head);
        const q_size, const k_size = p.asked(m);
        const q_line = kernels.lineOf(q_size);
        const k_line = kernels.lineOf(k_size);
        const turned = m.turns[0].len;
        const together = @intFromBool(m.family.turn == .neighbours);
        const shape = p.shapeOf(m, layer);
        const size = shape.size;
        const both = 2 * groups;
        const near = m.near(layer);
        const table = p.turns + 8 * p.batch * turned * @intFromBool(near and s.tables > 1);
        const sees = if (near) m.window else 1 << 30;
        const values = l.memory + groups * shape.groupBytes();
        const pairs = n * m.head / 2;
        try p.join(p.x, s.given, l.attention_norm, p.normed[s.how], n, s.kind);
        if (s.taps) |t| if (t.wants(layer)) {
            try p.fetch(t.room[0 .. n * m.width], p.x);
            t.keep(layer, t.room[0 .. n * m.width], m.width);
        };
        if (p.drafter) |drafter| if (p.cut.index == 0) if (drafter.tapOf(layer)) |tap| {
            if (drafter.isOn(p)) try drafter.takeHere(tap, p.x, n) else {
                try p.fetch(drafter.room[0 .. n * m.width], p.x);
                drafter.take(tap, 0, drafter.room[0 .. n * m.width]);
            }
        };
        // (a gate behind them wants the same rows)
        const all = [_]Job{ .{ .h = &l.q, .to = p.q, .line = q_line }, .{ .h = &l.k, .to = p.k, .line = k_line }, .{ .h = &l.v, .to = p.v, .line = k_line }, .{ .h = &l.attention_gate, .to = p.gate, .line = wide } };
        try p.times(&s.work, p.normed[s.how], width, all[0..if (p.smooth and l.attention_gate.out > 0) 4 else 3]);
        const turning = if (m.still(layer)) 0 else turned;
        // Answers alone: what follows is one kernel, not five.
        const alone = p.smooth and ask.pieces.len == 1 and !ask.pieces[0].prompt;
        const at_once = alone and l.q_norm != 0 and !m.family.norms_after and p.plan.kind == .f16 and m.head == 128 and size == 128 and (turning == 0 or turning == 64) and q_size == heads * m.head and k_size == groups * m.head;
        if (at_once) {
            var r = argsOf(.{ p.q, l.q_norm, p.heads, p.k, l.k_norm, l.memory, p.v, values, table, p.rows }, .{ n, heads, groups, q_line, k_line, together, shape.places, both, turning }, m.eps);
            r.f[1] = 0;
            try p.rounds.readied(c, r);
        } else if (l.q_norm != 0 and m.family.norms_after) {
            try c.team(.norm, argsOf(.{ p.q, l.q_norm, p.q }, .{ q_size, n, 1, q_line, q_line, 0 }, m.eps));
            try c.team(.norm, argsOf(.{ p.k, l.k_norm, p.k }, .{ k_size, n, 1, k_line, k_line, 0 }, m.eps));
        } else if (l.q_norm != 0) {
            try c.team(.norm, argsOf(.{ p.q, l.q_norm, p.q }, .{ m.head, n * q_size / m.head, q_size / m.head, q_line, q_line, 0 }, m.eps));
            try c.team(.norm, argsOf(.{ p.k, l.k_norm, p.k }, .{ m.head, n * k_size / m.head, k_size / m.head, k_line, k_line, 0 }, m.eps));
        }
        // Of all heads, when all had to be made, its own.
        const q = p.q + 4 * m.head * if (q_size > heads * m.head) p.cut.first_head else 0;
        const k = p.k + 4 * m.head * if (k_size > groups * m.head) p.cut.first_group else 0;
        if (at_once) {} else if (ask.pieces.len == 0) try p.rounds.turn(c, pairs * heads, argsOf(.{ q, p.heads, table }, .{ m.head, heads, q_line, together, n, 0, size, turning }, 0));
        if (at_once) {} else if (p.plan.kind == .f16) {
            try p.rounds.turn(c, pairs * groups, argsOf(.{ k, l.memory, table, p.v, values, p.rows }, .{ m.head, groups, k_line, together, shape.places, both, size, turning }, 0));
        } else {
            try p.rounds.turn(c, pairs * groups, argsOf(.{ k, p.loose[0], table, p.v, p.loose[1] }, .{ m.head, groups, k_line, together, n, 0, size, turning }, 0));
            for (p.loose, [2]u64{ l.memory, values }) |from, held| try c.each(.keep, size / kept.block * groups * n, argsOf(.{ from, held, p.rows }, .{ size, groups, n, shape.places, both, @backingInt(p.plan.kind) }, 0));
        }
        // What a gate stands behind stays whole until then.
        const gated = l.attention_gate.out > 0;
        var a = argsOf(.{ p.heads, l.memory, values, if (gated) p.up else p.mixed[s.how], p.rows }, .{ n, ask.rows[0].place, size, heads, m.heads / m.groups, wide, m.head, shape.places, if (gated) @backingInt(kernels.Store.f32) else s.kind, sees, both, ask.rows[0].slot }, m.score_scale);
        if (ask.prompt) a.p[4] = 0;
        a.p[5] = p.plan.block - 1;
        a.f[1] = m.attention_cap;
        if (ask.pieces.len > 0) try p.attendPieces(ask, a, q, q_line, table, turning, together, at_once, alone and gated) else try c.team(switch (p.plan.kind) {
            inline else => |kind| if (ask.prompt) @field(kernels.Team, "attend_" ++ @tagName(kind)) else @field(kernels.Team, "look_" ++ @tagName(kind)),
        }, a);
        if (gated and p.smooth) {
            try p.rounds.gate(c, p.gate, p.up, wide, n, 2, l.o.four, false);
            p.ready = p.mixed[s.how];
        } else if (gated) {
            try p.times(&s.work, p.normed[s.how], width, &.{.{ .h = &l.attention_gate, .to = p.gate, .line = wide }});
            try c.each(.gated, n * wide, argsOf(.{ p.gate, p.up, p.mixed[s.how] }, .{ s.kind, 2 }, 0));
        }
        try p.times(&s.work, p.mixed[s.how], wide, &.{.{ .h = &l.o, .to = p.fresh, .line = width }});
    }
    /// Attention for rows of several conversations: each piece of a prompt by
    /// itself, on the tensor cores, and the tokens of answers together. `a` is
    /// what it would be for all rows at once, whose keys are kept already.
    fn attendPieces(p: *Part, ask: *const decoder.Ask, a: Args, q: u64, q_line: usize, table: u64, turning: usize, together: u32, ready: bool, gated: bool) Error!void {
        const c = &p.card;
        const m = p.m.?;
        const heads: usize = a.n[3];
        const size: usize = a.n[2];
        const bytes: usize = if (a.n[8] == @backingInt(kernels.Store.f32)) 4 else 2;
        for (ask.pieces) |piece| {
            const at = p.heads + 2 * piece.from * heads * size;
            if (!ready) try p.rounds.turn(c, piece.count * m.head / 2 * heads, argsOf(.{ q + 4 * piece.from * q_line, at, table + 8 * piece.from * turning }, .{ m.head, heads, q_line, together, piece.count, 0, size, turning }, 0));
            const rows = ask.rows[piece.from..][0..piece.count];
            var b = a;
            b.p[0] = at;
            b.p[3] += bytes * piece.from * a.n[5];
            b.n[0] = @intCast(piece.count);
            if (piece.prompt) {
                b.p[4] = 0;
                b.n[1] = rows[0].place;
                b.n[11] = rows[0].slot;
                if (p.plan.kind == .f16 and p.rounds.on() and try p.rounds.prompt(c, b)) continue;
                try c.team(switch (p.plan.kind) {
                    inline else => |kind| @field(kernels.Team, "attend_" ++ @tagName(kind)),
                }, b);
                continue;
            }
            b.p[4] = p.rows + 8 * piece.from;
            var longest: usize = 0;
            for (rows) |row| longest = @max(longest, @min(row.place + 1, a.n[9]));
            const done = p.rounds.on() and switch (p.plan.kind) {
                inline else => |kind| try p.rounds.look(c, @field(kernels.Kept, @tagName(kind)), b, longest, gated),
            };
            if (!done) try c.team(switch (p.plan.kind) {
                inline else => |kind| @field(kernels.Team, "look_" ++ @tagName(kind)),
            }, b);
        }
    }
    /// The norm of what a part of a layer gave, in the families that have it.
    fn after(p: *Part, s: *const Pass, gain: u64) Error!void {
        const m = p.m.?;
        const width = kernels.lineOf(m.width);
        if (p.smooth) {
            p.owed = gain;
            return;
        }
        if (gain != 0) try p.card.team(.norm, argsOf(.{ p.fresh, gain, p.fresh }, .{ m.width, s.n, 1, width, width, 0 }, m.after_eps));
    }
    /// What attention gave is added, and what the forward part makes of it
    /// goes to `fresh`.
    fn forward(p: *Part, s: *const Pass, l: *const Layer, layer: usize) Error!void {
        const m = p.m.?;
        const width = kernels.lineOf(m.width);
        const inner = kernels.lineOf(p.cut.inner);
        p.four_next = l.gate.four;
        try p.join(p.x, p.fresh, l.forward_norm, p.normed[s.how], s.n, s.kind);
        if (l.router.out > 0) return p.experts(&s.work, l, layer, s.ask);
        p.halves = p.smooth and l.gate.four and l.down.four;
        try p.times(&s.work, p.normed[s.how], width, &.{ .{ .h = &l.gate, .to = p.gate, .line = inner }, .{ .h = &l.up, .to = p.up, .line = inner } });
        p.halves = false;
        if (p.smooth) {
            try p.rounds.gate(&p.card, p.gate, p.up, inner, s.n, @backingInt(m.family.bend), l.down.four, l.gate.four and l.down.four);
            p.ready = p.bent[s.how];
        } else try p.card.each(.gated, s.n * inner, argsOf(.{ p.gate, p.up, p.bent[s.how] }, .{ s.kind, @as(u32, @backingInt(m.family.bend)) }, 0));
        try p.times(&s.work, p.bent[s.how], inner, &.{.{ .h = &l.down, .to = p.fresh, .line = width }});
    }
    /// The first row whose scores were asked for.
    fn firstScore(s: *const Pass) usize {
        return switch (s.ask.scores) {
            .none => s.n,
            .last => s.n - 1,
            .each => 0,
        };
    }
    /// The scores of `lines` rows from row `i` on, or of those that are left,
    /// go to `scores`; returns how many.
    fn score(p: *Part, s: *const Pass, i: usize) Error!usize {
        const width = kernels.lineOf(p.m.?.width);
        const now = @min(p.lines, s.n - i);
        const wide = s.ask.wide or p.woven;
        const how = @intFromBool(wide);
        try p.join(p.x + 4 * i * width, s.given + 4 * i * width, p.norm, p.normed[how], now, @backingInt(@as(kernels.Store, if (wide) .bf16 else .f32)));
        const last: Work = .{ .n = now, .prompt = wide };
        try p.times(&last, p.normed[how], width, &.{.{ .h = &p.out, .to = p.scores, .line = p.cut.words }});
        return now;
    }
    /// The scores of rows that went through a norm already, of the words that
    /// this card has. Only on a last card, between two passes.
    pub fn wordsOf(p: *Part, n: usize, x: []const f32, to: []f32) Error!void {
        const m = p.m.?;
        const c = &p.card;
        try c.here();
        var done: usize = 0;
        while (done < n) {
            const now = @min(p.lines, n - done);
            const from = x[done * m.width ..][0 .. now * m.width];
            if (p.out.even) {
                for (0..now) |i| {
                    var halves: [@import("rows.sig").most_in]u16 = undefined;
                    for (from[i * m.width ..][0..m.width], halves[0..m.width]) |one, *to_it| to_it.* = @truncate(@as(u32, @bitCast(one)) >> 16);
                    try c.put(p.normed[1] + 2 * i * kernels.lineOf(m.width), std.mem.sliceAsBytes(halves[0..m.width]));
                }
            } else try p.bring(p.normed[0], from);
            const last: Work = .{ .n = now, .prompt = p.out.even };
            try p.times(&last, p.normed[@intFromBool(p.out.even)], kernels.lineOf(m.width), &.{.{ .h = &p.out, .to = p.scores, .line = p.cut.words }});
            for (0..now) |i| try c.get(std.mem.sliceAsBytes(to[(done + i) * m.vocabulary + p.cut.first_word ..][0..p.cut.words]), p.scores + 4 * i * p.cut.words);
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
        if (p.smooth) {
            try p.rounds.settle(&p.card, x, width, n, gain, m.eps, given, m.part_gain, if (given != 0) p.owed else 0, m.after_eps, p.four_next);
            p.four_next = false;
            p.ready = to;
            return;
        }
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
        try p.seenVotes(index, w.n);
        p.mark(index, .pick);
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
        p.mark(index, .experts);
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
        if (w.prompt and p.rounds.on()) {
            const from = if (p.ready == x) 0 else x;
            p.ready = 0;
            var took: [4]bool = @splat(false);
            for (jobs, 0..) |first, i| if (!took[i]) {
                var some: [4]Rounds.Job = undefined;
                var count: usize = 0;
                for (jobs[i..], took[i..jobs.len]) |j, *t| if (j.h.kind == first.h.kind and j.h.even == first.h.even and j.h.four == first.h.four) {
                    some[count] = .{ .w = j.h.at, .line = j.h.line(), .in = j.h.in, .out = j.h.out, .bias = j.h.bias, .to = j.to, .to_line = j.line, .even = j.h.even, .four = j.h.four, .scale = j.h.scale, .halves = p.halves and j.h.four };
                    count += 1;
                    t.* = true;
                };
                try p.rounds.products(&p.card, first.h.kind, from, x_line, w.n, some[0..count]);
            };
            return;
        }
        if (w.prompt) {
            for (jobs) |j| {
                const h = j.h;
                const a = argsOf(.{ h.at, x, h.bias, j.to }, .{ h.in, h.out, w.n, h.line(), x_line, j.line }, 0);
                try p.card.team(teamOf("product_", h.kind), a);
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
        if (p.card.context != null and p.card.driver.cuCtxSetCurrent(p.card.context) == 0) {
            p.book.close();
            p.watch.close(&p.card.driver);
            p.rounds.close(&p.card.driver);
            if (p.card.times) |t| t.close(&p.card);
        }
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

const windows = builtin.os.tag == .windows;
/// Linux has a loader of libraries only in libc.
const has_loader = builtin.os.tag == .linux and builtin.link_libc;
const Library = opaque {};
extern "kernel32" fn LoadLibraryExA([*:0]const u8, ?*anyopaque, u32) callconv(.winapi) ?*Library;
extern "kernel32" fn GetProcAddress(*Library, [*:0]const u8) callconv(.winapi) ?*const anyopaque;

/// The part of NVIDIA's driver that runs programs on the card.
fn openLibrary() ?*Library {
    if (windows) {
        const system_folder_only = 0x800;
        return LoadLibraryExA("nvcuda.dll", null, system_folder_only);
    }
    if (has_loader) {
        // Where the loader looks, and where WSL has it.
        for ([_][*:0]const u8{ "libcuda.so.1", "/usr/lib/wsl/lib/libcuda.so.1" }) |path| {
            if (std.c.dlopen(path, .{ .NOW = true })) |library| return @ptrCast(library);
        }
    }
    return null;
}
fn functionOf(library: *Library, name: [*:0]const u8) ?*const anyopaque {
    if (windows) return GetProcAddress(library, name);
    if (has_loader) return std.c.dlsym(library, name);
    return null;
}

/// Names and types from cuda.h; the versions are what its macros choose. What
/// one of the systems does not have is void there.
pub const Driver = struct {
    cuInit: *const fn (u32) callconv(.c) c_int,
    cuDeviceGetCount: *const fn (*c_int) callconv(.c) c_int,
    cuDeviceGet: *const fn (*c_int, c_int) callconv(.c) c_int,
    cuDeviceGetName: *const fn ([*]u8, c_int, c_int) callconv(.c) c_int,
    cuDeviceGetLuid: if (windows) *const fn (*[8]u8, *c_uint, c_int) callconv(.c) c_int else void,
    cuDeviceGetUuid: if (windows) void else *const fn (*[16]u8, c_int) callconv(.c) c_int,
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
    cuMemcpyDtoD_v2: *const fn (u64, u64, usize) callconv(.c) c_int,
    cuMemcpyPeer: *const fn (u64, ?*anyopaque, u64, ?*anyopaque, usize) callconv(.c) c_int,
    cuDeviceCanAccessPeer: *const fn (*c_int, c_int, c_int) callconv(.c) c_int,
    cuCtxEnablePeerAccess: *const fn (?*anyopaque, u32) callconv(.c) c_int,
    cuModuleLoadDataEx: *const fn (*?*anyopaque, *const anyopaque, u32, [*]const c_int, [*]const ?*anyopaque) callconv(.c) c_int,
    cuModuleUnload: *const fn (?*anyopaque) callconv(.c) c_int,
    cuModuleGetFunction: *const fn (*?*anyopaque, ?*anyopaque, [*:0]const u8) callconv(.c) c_int,
    cuEventCreate: *const fn (*?*anyopaque, u32) callconv(.c) c_int,
    cuMemGetAllocationGranularity: *const fn (*usize, *const card_book.Property, c_int) callconv(.c) c_int,
    cuMemAddressReserve: *const fn (*u64, usize, usize, u64, u64) callconv(.c) c_int,
    cuMemAddressFree: *const fn (u64, usize) callconv(.c) c_int,
    cuMemCreate: *const fn (*u64, usize, *const card_book.Property, u64) callconv(.c) c_int,
    cuMemRelease: *const fn (u64) callconv(.c) c_int,
    cuMemMap: *const fn (u64, usize, usize, u64, u64) callconv(.c) c_int,
    cuMemUnmap: *const fn (u64, usize) callconv(.c) c_int,
    cuMemSetAccess: *const fn (u64, usize, *const card_book.Access, usize) callconv(.c) c_int,
    cuEventRecord: *const fn (?*anyopaque, ?*anyopaque) callconv(.c) c_int,
    /// In milliseconds, to about half a microsecond.
    cuEventElapsedTime: *const fn (*f32, ?*anyopaque, ?*anyopaque) callconv(.c) c_int,
    cuEventDestroy_v2: *const fn (?*anyopaque) callconv(.c) c_int,
    cuLaunchKernel: *const fn (?*anyopaque, u32, u32, u32, u32, u32, u32, u32, ?*anyopaque, [*]const ?*const anyopaque, ?*anyopaque) callconv(.c) c_int,

    pub fn load() ?Driver {
        const library = openLibrary() orelse return null;
        var d: Driver = undefined;
        inline for (@typeInfo(Driver).@"struct".field_names) |name| {
            if (@FieldType(Driver, name) != void) @field(d, name) = @ptrCast(functionOf(library, name) orelse return null);
        }
        return d;
    }
    pub fn devices(d: *const Driver) usize {
        var count: c_int = 0;
        if (d.cuInit(0) != 0 or d.cuDeviceGetCount(&count) != 0 or count < 1) return 0;
        return @intCast(count);
    }
    /// The place of a card in the driver's list of `count`.
    pub fn find(d: *const Driver, name: Name, count: usize) ?usize {
        switch (name) {
            .index => |i| return if (i < count) i else null,
            .luid => |wanted| if (windows) for (0..count) |i| {
                var device: c_int = 0;
                var bytes: [8]u8 = undefined;
                var nodes: c_uint = 0;
                if (d.cuDeviceGet(&device, @intCast(i)) == 0 and d.cuDeviceGetLuid(&bytes, &nodes, device) == 0 and std.mem.readInt(u64, &bytes, .little) == wanted) return i;
            },
            .uuid => |wanted| if (!windows) for (0..count) |i| {
                var device: c_int = 0;
                var bytes: [16]u8 = undefined;
                if (d.cuDeviceGet(&device, @intCast(i)) == 0 and d.cuDeviceGetUuid(&bytes, device) == 0 and std.mem.eql(u8, &bytes, &wanted)) return i;
            },
        }
        return null;
    }
    const Name = @import("cards.sig").Wish.Name;
};

test "pieces of a layer follow the shares and end between blocks" {
    const t = std.testing;
    // All of it, whatever the shares; each has a step at least.
    const Case = struct { all: usize, step: usize, shares: []const f32, want: []const [2]usize };
    for ([_]Case{
        .{ .all = 8192, .step = 256, .shares = &.{ 1, 1 }, .want = &.{ .{ 0, 4096 }, .{ 4096, 4096 } } },
        .{ .all = 8192, .step = 256, .shares = &.{ 3, 1 }, .want = &.{ .{ 0, 6144 }, .{ 6144, 2048 } } },
        .{ .all = 8960, .step = 256, .shares = &.{ 1, 1, 1 }, .want = &.{ .{ 0, 3072 }, .{ 3072, 2816 }, .{ 5888, 3072 } } },
        .{ .all = 5, .step = 1, .shares = &.{ 1000, 1, 1 }, .want = &.{ .{ 0, 3 }, .{ 3, 1 }, .{ 4, 1 } } },
        .{ .all = 151936, .step = 16, .shares = &.{ 1, 1 }, .want = &.{ .{ 0, 75968 }, .{ 75968, 75968 } } },
        // What is not a whole step goes to the last.
        .{ .all = 1000, .step = 256, .shares = &.{ 1, 1 }, .want = &.{ .{ 0, 512 }, .{ 512, 488 } } },
    }) |x| for (x.want, 0..) |want, i| try t.expectEqual(want, Cut.run(x.all, x.step, i, x.shares).?);
    try t.expect(Cut.run(3, 4, 0, &.{ 1, 1 }) == null);
    try t.expect(Cut.run(5, 4, 0, &.{ 1, 1 }) == null);

    // A piece of the rows of a packed matrix is made of its blocks.
    var bytes: [2 * 34 * 4]u8 = undefined;
    for (&bytes, 0..) |*b, i| b.* = @truncate(i);
    const w: model.Matrix = .{ .type = .q8_0, .bytes = &bytes, .out = 2, .in = 128 };
    const right: Slice = .columns(&w, 64, 64);
    try t.expectEqualSlices(u8, bytes[34 * 4 + 34 * 2 ..], right.row(1));
    try t.expectEqual(4 * 34, right.fileBytes());
    const below: Slice = .rows(&w, 1, 1);
    try t.expectEqualSlices(u8, bytes[34 * 4 ..], below.row(0));
}
