//! Registers, by priority: live ranges with holes, the most often used first, each into a
//! free register that saves the most copies. What finds none lives on the stack, with short
//! ranges around its uses, and the round starts over.
//!
//! What a processor asks for is its `Target`: here x86-64's, in arm64.sig ARM64's.
//!
//! x86-64's numbers: 0-15 general (encoding order), 16-31 vector.

const std = @import("std");
const ir = @import("ir.sig");
const cfg = @import("cfg.sig");
const variables = @import("variables.sig");
const x86_vector = @import("x86_vector.sig");
const Func = ir.Func;
const Scratch = ir.Scratch;
const Error = ir.Error;
const V = ir.V;
const B = ir.B;
const none = ir.none;
const placement = @import("placement.sig");

pub const rax = 0;
pub const rcx = 1;
pub const rdx = 2;
pub const rsp = 4;
pub const rbp = 5;
/// For breaking copy cycles and indirect calls; no value lives there.
pub const scratch_gp = 10;
pub const scratch_sse = 30;
pub const scratch_mem = 31;
pub const no_reg: u8 = 0xff;

/// Positions inside an instruction: operands are read at 0, registers it destroys and
/// operands that must outlast the first write are held at 1, the result is written at 2.
const use_at = 0;
pub const late = 1;
pub const def_at = 2;
const step = 4;
/// The second such register, where no vector register may be used.
pub const scratch_two = 11;

pub const Seg = struct { start: u32, end: u32, next: u32 };
const Tie = struct { with: V, reg: u8, weight: f32, next: u32 };

pub const Result = struct {
    /// Register of each value; no_reg: none (a constant, or `slot` has it).
    reg: []u8,
    /// Stack slot of a spilled value.
    slot: []u32,
    used_gp: u32,
    used_sse: u32,
    /// When which value was where.
    live: variables.Live = .{},
};

pub const Config = Conf;
const Conf = struct {
    /// Registers a function must give back as it found them.
    saved_gp: u32,
    saved_sse: u32 = 0,
    bmi2: bool = false,
    avx: bool = false,
    /// Only general registers may be used: `scratch_two` holds what is copied from memory to memory.
    general: bool = false,
};

pub const Ra = struct {
    f: *Func,
    s: *Scratch,
    pos: []u32,
    seg: []u32, // head per value
    segs: []Seg,
    nsegs: u32 = 0,
    tie: []u32,
    ties: []Tie,
    nties: u32 = 0,
    weight: []f32,
    len: []u32,
    busy: [64][]u64,
    npos: u32,

    fn addSeg(r: *Ra, v: V, start: u32, end: u32) Error!void {
        if (r.nsegs == r.segs.len) return error.NoSpace;
        r.segs[r.nsegs] = .{ .start = start, .end = end, .next = r.seg[v] };
        r.seg[v] = r.nsegs;
        r.nsegs += 1;
        r.len[v] += end - start + 1;
    }
    pub fn addTie(r: *Ra, v: V, with: V, reg: u8, w: f32) void {
        if (r.nties == r.ties.len) return; // only a preference
        r.ties[r.nties] = .{ .with = with, .reg = reg, .weight = w, .next = r.tie[v] };
        r.tie[v] = r.nties;
        r.nties += 1;
    }
    fn free(r: *const Ra, reg: u32, v: V) bool {
        return r.apartFrom(r.busy[reg], v);
    }
    /// Whether nothing of `v` is in `map`.
    fn apartFrom(r: *const Ra, map: []const u64, v: V) bool {
        var k = r.seg[v];
        while (k != none) : (k = r.segs[k].next) {
            const g = r.segs[k];
            var w = g.start >> 6;
            const lastw = g.end >> 6;
            while (w <= lastw) : (w += 1) if (map[w] & mask(g, w) != 0) return false;
        }
        return true;
    }
    /// The best free register for `v0`, or for all that share with it.
    fn pick(r: *const Ra, comptime T: type, conf: T.Config, reg: []const u8, used: u64, asked: *const [T.regs]bool, v0: V, next: ?[]const V) u8 {
        const f = r.f;
        const sse = f.insts[v0].ty.isSse();
        var score: [T.regs]f32 = @splat(0);
        var m = v0;
        while (m != none) : (m = if (next) |x| x[m] else none) {
            var t = r.tie[m];
            while (t != none) : (t = r.ties[t].next) {
                const g = if (r.ties[t].with == none) r.ties[t].reg else reg[r.ties[t].with];
                if (g != no_reg) {
                    score[g] += r.ties[t].weight;
                    continue;
                }
                // None yet: where that one wants to go.
                var u = r.tie[r.ties[t].with];
                for (0..8) |_| {
                    if (u == none) break;
                    if (r.ties[u].with == none) score[r.ties[u].reg] += 0.5 * @min(r.ties[t].weight, r.ties[u].weight);
                    u = r.ties[u].next;
                }
            }
            // Where one kind of general register suits the value better than another.
            if (comptime @hasDecl(T, "bias")) for (score[0..T.vec], 0..) |*x, g| {
                x.* += T.bias(conf, m, g);
            };
        }
        var best: u8 = no_reg;
        var best_score: f32 = -1e30;
        const from: u8 = if (sse) T.vec else 0;
        for (from..from + T.vec) |g| {
            if (!T.allowed(@intCast(g), f.insts[v0].ty)) continue;
            var sc = score[g];
            // A register the caller wants back costs a push and a pop.
            const saved = if (sse) (conf.saved_sse >> @intCast(g - T.vec)) & 1 else (conf.saved_gp >> @intCast(g)) & 1;
            if (saved != 0 and (used >> @intCast(g)) & 1 == 0) sc -= 1.5;
            // What lives across calls needs these; others leave them alone if they can.
            if (saved != 0) sc -= 0.002;
            if (T.costly(g)) sc -= 0.001;
            if (asked[g]) sc -= 0.0005;
            if (sc <= best_score) continue;
            m = v0;
            while (m != none and r.free(@intCast(g), m)) m = if (next) |x| x[m] else none;
            if (m == none) {
                best = @intCast(g);
                best_score = sc;
            }
        }
        return best;
    }
    /// Joins the webs `a` and `b` unless two of their values live at the same time.
    fn join(r: *Ra, web: []V, next: []V, room: []u64, a: V, b: V) void {
        if (a == b) return;
        var apart = true;
        var m = a;
        while (m != none) : (m = next[m]) {
            var k = r.seg[m];
            while (k != none) : (k = r.segs[k].next) {
                var w = r.segs[k].start >> 6;
                while (w <= r.segs[k].end >> 6) : (w += 1) room[w] |= mask(r.segs[k], w);
            }
        }
        m = b;
        check: while (m != none) : (m = next[m]) {
            var k = r.seg[m];
            while (k != none) : (k = r.segs[k].next) {
                var w = r.segs[k].start >> 6;
                while (w <= r.segs[k].end >> 6) : (w += 1) if (room[w] & mask(r.segs[k], w) != 0) {
                    apart = false;
                    break :check;
                };
            }
        }
        m = a;
        while (m != none) : (m = next[m]) {
            var k = r.seg[m];
            while (k != none) : (k = r.segs[k].next) @memset(room[r.segs[k].start >> 6 .. (r.segs[k].end >> 6) + 1], 0);
        }
        if (!apart) return;
        const wa = r.weight[a] * @as(f32, @floatFromInt(r.len[a] + 8));
        const wb = r.weight[b] * @as(f32, @floatFromInt(r.len[b] + 8));
        const total = r.len[a] + r.len[b];
        m = b;
        var last = b;
        while (m != none) : (m = next[m]) {
            web[m] = a;
            last = m;
        }
        next[last] = next[a];
        next[a] = b;
        // Of the web, for the order; each value keeps its own ranges.
        r.len[a] = total;
        r.weight[a] = (wa + wb) / @as(f32, @floatFromInt(total + 8));
    }
    fn take(r: *Ra, reg: u32, v: V) void {
        var k = r.seg[v];
        while (k != none) : (k = r.segs[k].next) r.hold(reg, r.segs[k]);
    }
    fn giveBack(r: *Ra, reg: u32, v: V) void {
        var k = r.seg[v];
        while (k != none) : (k = r.segs[k].next) {
            const g = r.segs[k];
            var w = g.start >> 6;
            while (w <= g.end >> 6) : (w += 1) r.busy[reg][w] &= ~mask(g, w);
        }
    }
    pub fn hold(r: *Ra, reg: u32, g: Seg) void {
        var w = g.start >> 6;
        while (w <= g.end >> 6) : (w += 1) r.busy[reg][w] |= mask(g, w);
    }
    fn mask(g: Seg, w: u32) u64 {
        var m: u64 = ~@as(u64, 0);
        if (w == g.start >> 6) m &= ~@as(u64, 0) << @intCast(g.start & 63);
        if (w == g.end >> 6) m &= ~@as(u64, 0) >> @intCast(63 - (g.end & 63));
        return m;
    }
};

pub fn hasReg(f: *const Func, v: V) bool {
    const i = &f.insts[v];
    return switch (i.op) {
        .nop, .store, .memcpy, .memmove, .memset, .br, .cbr, .brcc, .table, .invoke, .ret, .unreach, .trap, .cmpf, .testf, .fcmpf, .spill, .slot => false,
        .call => i.ty != .void,
        else => i.ty != .void,
    };
}

/// What the allocator has to know about x86-64.
pub const X86 = struct {
    pub const Config = Conf;
    pub const regs = 32;
    pub const vec = 16;
    pub const fixed = [_]u8{ rsp, rbp, scratch_gp, scratch_sse, scratch_mem };

    pub fn allowed(_: u32, _: ir.Ty) bool {
        return true;
    }
    /// DWARF's number of a register.
    pub fn dwarf(g: u8) u16 {
        const first = [8]u8{ 0, 2, 1, 3, 7, 6, 4, 5 };
        return if (g < 8) first[g] else if (g < 16) g else @as(u16, g) - 16 + 17;
    }
    /// Without the longer encodings where nothing else decides.
    pub fn costly(g: usize) bool {
        return g & 8 != 0;
    }
    /// Operand `k` must stay in its register until the result is written.
    pub fn isLate(f: *const Func, v: V, k: u32, cfg_: Conf) bool {
        const i = &f.insts[v];
        return switch (i.op) {
            // dst = a op b: a moves into dst first.
            .blend => k == 0 and !cfg_.avx,
            .mask => k == 1 and !cfg_.avx,
            .sub, .fsub, .fdiv, .fmin, .fmax => if (i.flags.mem) k >= 1 else k == 1 and !(i.ty.isSse() and cfg_.avx),
            .add, .mul, .@"and", .@"or", .xor, .fadd, .fmul => i.flags.mem and k >= 1,
            .udiv, .sdiv, .urem, .srem => k == 1,
            .mulhu, .mulhs => k == 1,
            .selcc => k == 1,
            .fma => k >= 1,
            .swap, .fetchadd => k == 0,
            .cas => k <= 1,
            .hadd => true,
            .fneg, .fabs => true,
            .x86 => x86_vector.isLate(i.aux, k, cfg_.avx),
            else => false,
        };
    }

    fn isSmallConst(f: *const Func, x: V) bool {
        const d = &f.insts[x];
        return d.op == .iconst and d.ty.isInt() and d.imm >= std.math.minInt(i32) and d.imm <= std.math.maxInt(i32);
    }

    /// This operand is read as a constant or a stack address, not from a register.
    pub fn isDirect(f: *const Func, v: V, k: u32) bool {
        const x = f.operand(v, k).?.*;
        const d = &f.insts[x];
        if (d.op == .slot) return true;
        if (!isSmallConst(f, x)) return false;
        return switch (f.insts[v].op) {
            .phi, .ret => true,
            .call => k > 0,
            .store => k == 2,
            else => false,
        };
    }

    /// Registers that instructions insist on, and copies worth saving.
    pub fn constraints(r: *Ra, conf: Conf) Error!void {
        const f = r.f;
        for (f.rpo[0..f.nr]) |b| {
            const w = freq(f, b);
            var v = f.blocks[b].first;
            while (v != none) : (v = f.insts[v].next) {
                const i = &f.insts[v];
                const p = r.pos[v];
                switch (i.op) {
                    .memcpy, .memmove, .memset => return error.Unsupported,
                    .udiv, .sdiv, .urem, .srem, .mulhu, .mulhs => {
                        r.hold(rax, .{ .start = p + late, .end = p + late, .next = 0 });
                        r.hold(rdx, .{ .start = p + late, .end = p + late, .next = 0 });
                        const hi = i.op == .urem or i.op == .srem or i.op == .mulhu or i.op == .mulhs;
                        r.addTie(v, none, if (hi) rdx else rax, w);
                        r.addTie(i.a, none, rax, w);
                    },
                    .cas => {
                        r.hold(rax, .{ .start = p + late, .end = p + late, .next = 0 });
                        r.addTie(v, none, rax, w);
                        r.addTie(i.c, none, rax, w);
                    },
                    .swap, .fetchadd => {
                        r.addTie(v, i.c, 0, w);
                        r.addTie(i.c, v, 0, w);
                    },
                    .shl, .shr, .sar, .extr => if (i.b != none and (!conf.bmi2 or i.op == .extr)) {
                        r.hold(rcx, .{ .start = p + late, .end = p + def_at, .next = 0 });
                        r.addTie(i.b, none, rcx, w);
                        r.addTie(v, i.a, 0, w);
                        r.addTie(i.a, v, 0, w);
                    } else {
                        r.addTie(v, i.a, 0, w);
                        r.addTie(i.a, v, 0, w);
                    },
                    .selcc => {
                        r.addTie(v, i.c, 0, w);
                        r.addTie(i.c, v, 0, w);
                    },
                    .add, .sub, .mul, .@"and", .@"or", .xor, .neg, .not, .fadd, .fsub, .fmul, .fdiv, .fmin, .fmax, .smin, .smax, .umin, .umax, .pairs, .mask, .copy, .trunc, .zext, .sext, .bswap, .bitcast, .fma => {
                        if (i.ty.isSse() and conf.avx and i.op != .copy and i.op != .fma) continue;
                        if (i.a != none) {
                            r.addTie(v, i.a, 0, w);
                            r.addTie(i.a, v, 0, w);
                        }
                        if (i.op.commutes() and i.b != none and !i.flags.mem) {
                            r.addTie(v, i.b, 0, w * 0.9);
                            r.addTie(i.b, v, 0, w * 0.9);
                        }
                    },
                    .x86 => if (x86_vector.isTied(i.aux, conf.avx)) {
                        r.addTie(v, i.a, 0, w);
                        r.addTie(i.a, v, 0, w);
                    },
                    else => {},
                }
            }
        }
    }
};

pub const isDirect = X86.isDirect;
pub const run = For(X86).run;

pub fn freq(f: *const Func, b: B) f32 {
    var x: f32 = 1;
    for (0..@min(f.blocks[b].depth, 6)) |_| x *= 10;
    return x * placement.weight(f, b);
}

/// Where the conventions want values, and copies worth saving, on every processor.
fn conventions(comptime T: type, r: *Ra) void {
    const f = r.f;
    for (f.rpo[0..f.nr]) |b| {
        const w = freq(f, b);
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            const p = r.pos[v];
            switch (i.op) {
                .param => {
                    const loc: ir.Loc = @bitCast(i.aux);
                    if (loc.kind != .stack) r.addTie(v, none, regOf(T, i.aux), w);
                },
                .phi => for (f.inputs(v), f.preds(b)) |x, q| {
                    const wq = freq(f, q);
                    r.addTie(v, x, 0, wq);
                    r.addTie(x, v, 0, wq);
                },
                .call => {
                    const c = f.call(v);
                    // What stands in an argument's register gets lost there, also where the callee, or a
                    // piece of text, leaves the argument alone.
                    {
                        const ar = f.args(v);
                        var k: usize = 0;
                        while (k < ar.len) : (k += 2) {
                            const loc: ir.Loc = @bitCast(ar[k + 1]);
                            if (loc.kind == .stack or regOf(T, ar[k + 1]) >= 2 * T.vec) continue;
                            const bit = @as(u64, 1) << @intCast(regOf(T, ar[k + 1]));
                            c.gp_clobber |= @truncate(bit & ((@as(u64, 1) << T.vec) - 1));
                            c.sse_clobber |= @truncate(bit >> T.vec);
                        }
                    }
                    for (0..T.vec) |g| if ((c.gp_clobber >> @intCast(g)) & 1 != 0) r.hold(@intCast(g), .{ .start = p + late, .end = p + late, .next = 0 });
                    for (0..T.vec) |g| if ((c.sse_clobber >> @intCast(g)) & 1 != 0) r.hold(@intCast(T.vec + g), .{ .start = p + late, .end = p + late, .next = 0 });
                    const ar = f.args(v);
                    var k: usize = 0;
                    while (k < ar.len) : (k += 2) {
                        const loc: ir.Loc = @bitCast(ar[k + 1]);
                        if (loc.kind != .stack and ar[k] != none) r.addTie(ar[k], none, regOf(T, ar[k + 1]), w);
                    }
                    if (c.ret[0] != none) r.addTie(v, none, regOf(T, c.ret[0]), w);
                },
                .callres => {
                    const c = f.call(i.a);
                    r.addTie(v, none, regOf(T, c.place(1 + @as(usize, @intCast(i.imm)))), w);
                },
                .ret => {
                    const ar = f.rets(v);
                    var k: usize = 0;
                    while (k < ar.len) : (k += 2) {
                        const loc: ir.Loc = @bitCast(ar[k + 1]);
                        if (loc.kind != .stack and ar[k] != none) r.addTie(ar[k], none, regOf(T, ar[k + 1]), w);
                    }
                },
                else => {},
            }
        }
    }
}

pub fn locReg(loc: u32) u8 {
    return regOf(X86, loc);
}
pub fn regOf(comptime T: type, loc: u32) u8 {
    const l: ir.Loc = @bitCast(loc);
    return switch (l.kind) {
        .gp => @intCast(l.n),
        .sse => @intCast(T.vec + l.n),
        .stack => no_reg,
    };
}

/// The allocator for one kind of processor.
pub fn For(comptime T: type) type {
    return struct {
        pub fn run(f: *Func, s: *Scratch, conf: T.Config) Error!Result {
            // Edges that need copies and cannot hold them.
            for (0..f.nr) |ri| {
                const b = f.rpo[ri];
                const n = f.nsucc(b);
                // All its entries lead to one place.
                if (n == 1 and f.insts[f.term(b)].op == .table) cfg.choose(f, b, 0);
                if (n < 2) continue;
                for (0..n) |k| {
                    const t = f.succs(b)[k];
                    if (f.blocks[t].npreds > 1) _ = try cfg.splitEdge(f, b, k);
                }
            }
            try cfg.analyze(f, s);

            const reg = try s.fill(u8, f.insts.len, no_reg);
            const slot = try s.fill(u32, f.insts.len, none);
            const short = try s.fill(bool, f.insts.len, false);
            const mark = s.pos;
            var live: variables.Live = .{};
            var round: u32 = 0;
            while (true) : (round += 1) {
                // Every round puts at least one more value into memory, so it ends. Few functions need
                // more than three; one full of vectors in 32-bit registers needs over twelve.
                if (round == 200) return error.Unsupported;
                s.pos = mark;
                @memset(reg, no_reg);
                var used: u64 = 0;
                if (try assign(f, s, conf, reg, slot, short, &used, &live)) {
                    if (comptime T == X86) if (conf.general) {
                        used |= (1 << scratch_gp) | (1 << scratch_two);
                    };
                    // What a callee of another convention destroys, this function has destroyed too.
                    for (f.rpo[0..f.nr]) |b| {
                        var v = f.blocks[b].first;
                        while (v != none) : (v = f.insts[v].next) if (f.insts[v].op == .call) {
                            used |= f.call(v).gp_clobber | (@as(u64, f.call(v).sse_clobber) << T.vec);
                        };
                    }
                    return .{ .reg = reg, .slot = slot, .used_gp = @intCast(used & ((1 << T.vec) - 1)), .used_sse = @intCast(used >> T.vec), .live = live };
                }
            }
        }

        fn assign(f: *Func, s: *Scratch, conf: T.Config, reg: []u8, slot: []u32, short: []bool, used: *u64, live: *variables.Live) Error!bool {
            const pos = try s.fill(u32, f.insts.len, none);
            const start = try s.take(u32, f.nb);
            const end = try s.take(u32, f.nb);
            var n: u32 = 0;
            for (f.rpo[0..f.nr]) |b| {
                start[b] = n;
                n += step;
                var v = f.blocks[b].first;
                while (v != none) : (v = f.insts[v].next) {
                    if (f.insts[v].op == .phi or (f.insts[v].op == .param)) {
                        pos[v] = start[b];
                        continue;
                    }
                    if (f.insts[v].op == .callres) {
                        pos[v] = pos[f.insts[v].a];
                        continue;
                    }
                    pos[v] = n;
                    n += step;
                }
                end[b] = n - 1;
            }
            var r: Ra = .{
                .f = f,
                .s = s,
                .pos = pos,
                .seg = try s.fill(u32, f.n, none),
                .segs = undefined,
                .tie = try s.fill(u32, f.n, none),
                .ties = try s.take(Tie, 4 * @as(usize, f.n) + 64),
                .weight = try s.fill(f32, f.n, 0),
                .len = try s.fill(u32, f.n, 0),
                .busy = undefined,
                .npos = n,
            };
            for (r.busy[0..T.regs]) |*m| m.* = try s.fill(u64, n / 64 + 1, 0);
            for (T.fixed) |g| @memset(r.busy[g], ~@as(u64, 0));
            if (comptime T == X86) if (conf.general) @memset(r.busy[scratch_two], ~@as(u64, 0));

            // Uses of each value.
            const Use = struct { v: V, k: u32 };
            const first = try s.fill(u32, f.n + 1, 0);
            for (f.rpo[0..f.nr]) |b| {
                var v = f.blocks[b].first;
                while (v != none) : (v = f.insts[v].next) {
                    var k: u32 = 0;
                    while (f.operand(v, k)) |p| : (k += 1) if (p.* != none) {
                        first[p.* + 1] += 1;
                    };
                }
            }
            for (1..f.n + 1) |i| first[i] += first[i - 1];
            const uses = try s.take(Use, first[f.n]);
            const fillp = try s.take(u32, f.n);
            @memcpy(fillp, first[0..f.n]);
            for (f.rpo[0..f.nr]) |b| {
                var v = f.blocks[b].first;
                while (v != none) : (v = f.insts[v].next) {
                    var k: u32 = 0;
                    while (f.operand(v, k)) |p| : (k += 1) if (p.* != none) {
                        uses[fillp[p.*]] = .{ .v = v, .k = k };
                        fillp[p.*] += 1;
                    };
                }
            }

            // What a register for the value saves.
            const gain = try s.fill(f32, f.n, 0);

            // Live ranges.
            const last = try s.fill(u32, f.nb, 0);
            const stamp = try s.fill(u32, f.nb, none);
            const live_in = try s.fill(u32, f.nb, none);
            const touched = try s.take(B, f.nb);
            const work = try s.take(B, f.nb);
            // How many there are is known afterwards: a value of a loop with many blocks is in all of
            // them, and where constants need registers there are many such values.
            const from = std.mem.alignForward(usize, s.pos, @alignOf(Seg));
            if (from > s.mem.len) return error.NoSpace;
            r.segs = try s.take(Seg, @min((s.mem.len - from) / @sizeOf(Seg), none));
            for (f.rpo[0..f.nr]) |b| {
                var v = f.blocks[b].first;
                while (v != none) : (v = f.insts[v].next) {
                    if (!hasReg(f, v)) continue;
                    var nt: usize = 0;
                    var nw: usize = 0;
                    const p0 = pos[v] + @as(u32, if (f.insts[v].op == .phi or f.insts[v].op == .param) 0 else def_at);
                    stamp[b] = v;
                    last[b] = p0;
                    touched[nt] = b;
                    nt += 1;
                    var w: f32 = if (f.insts[v].op == .param) 0.5 else freq(f, b);
                    for (uses[first[v]..first[v + 1]]) |u| {
                        if (T.isDirect(f, u.v, u.k)) continue;
                        const iu = &f.insts[u.v];
                        var ub = iu.block;
                        var up = pos[u.v] + if (T.isLate(f, u.v, u.k, conf)) @as(u32, def_at) else use_at;
                        if (iu.op == .callres) continue;
                        if (iu.op == .phi) {
                            ub = f.preds(ub)[u.k];
                            up = end[ub];
                        }
                        w += freq(f, ub);
                        if (stamp[ub] != v) {
                            stamp[ub] = v;
                            last[ub] = 0;
                            touched[nt] = ub;
                            nt += 1;
                        }
                        last[ub] = @max(last[ub], up);
                        if (ub != b and live_in[ub] != v) {
                            live_in[ub] = v;
                            work[nw] = ub;
                            nw += 1;
                        }
                    }
                    while (nw > 0) {
                        nw -= 1;
                        for (f.preds(work[nw])) |q| {
                            if (stamp[q] != v) {
                                stamp[q] = v;
                                touched[nt] = q;
                                nt += 1;
                            }
                            last[q] = end[q];
                            if (q != b and live_in[q] != v) {
                                live_in[q] = v;
                                work[nw] = q;
                                nw += 1;
                            }
                        }
                    }
                    // Read only as a constant, or not at all: no register.
                    if (nt == 1 and last[b] == p0) switch (f.insts[v].op) {
                        .iconst, .sym, .call, .callres, .param, .phi => continue,
                        else => {},
                    };
                    for (touched[0..nt]) |t| try r.addSeg(v, if (t == b) p0 else start[t], last[t]);
                    // Cheap to make again: spill it sooner.
                    if (f.insts[v].op == .iconst or f.insts[v].op == .sym) w *= 0.5;
                    r.weight[v] = w / @as(f32, @floatFromInt(r.len[v] + 8));
                    gain[v] = w;
                    if (short[v]) r.weight[v] = std.math.floatMax(f32) / @as(f32, @floatFromInt(r.len[v]));
                }
            }
            r.segs = r.segs[0..r.nsegs];
            s.pos = from + r.segs.len * @sizeOf(Seg);
            conventions(T, &r);
            try T.constraints(&r, conf);
            // Where the registers are not for values.
            var kept: [T.regs][]const u64 = undefined;
            for (&kept, r.busy[0..T.regs]) |*to, x| {
                const copy = try s.take(u64, x.len);
                @memcpy(copy, x);
                to.* = copy;
            }

            // A value of a loop and its next value share a register where they never live together.
            const web = try s.take(V, f.n); // the first of those that share
            const next = try s.fill(V, f.n, none);
            for (web, 0..) |*w, i| w.* = @intCast(i);
            const room = try s.fill(u64, n / 64 + 1, 0);
            var deep: u32 = 0;
            for (f.rpo[0..f.nr]) |b| deep = @max(deep, f.blocks[b].depth);
            deep = @min(deep, 6);
            while (true) : (deep -= 1) {
                for (f.rpo[0..f.nr]) |b| {
                    var v = f.blocks[b].first;
                    while (v != none and f.insts[v].op == .phi) : (v = f.insts[v].next) {
                        if (r.seg[v] == none or slot[v] != none or short[v]) continue;
                        for (f.inputs(v), f.preds(b)) |x, q| {
                            if (@min(f.blocks[q].depth, 6) != deep) continue;
                            if (x == none or r.seg[x] == none or slot[x] != none or short[x] or !hasReg(f, x)) continue;
                            if (f.insts[x].ty.isSse() != f.insts[v].ty.isSse() or f.insts[x].ty.size() != f.insts[v].ty.size()) continue;
                            if (f.insts[x].op == .iconst or f.insts[x].op == .sym) continue;
                            r.join(web, next, room, web[v], web[x]);
                        }
                    }
                }
                if (deep == 0) break;
            }
            // Registers that conventions fill: others leave them alone if they can.
            var asked: [T.regs]bool = @splat(false);
            for (r.ties[0..r.nties]) |t| if (t.with == none) {
                asked[t.reg] = true;
            };

            // The most valuable first.
            var nv: usize = 0;
            const order = try s.take(V, f.n);
            for (f.rpo[0..f.nr]) |b| {
                var v = f.blocks[b].first;
                while (v != none) : (v = f.insts[v].next) if (hasReg(f, v) and r.seg[v] != none and slot[v] == none and web[v] == v) {
                    order[nv] = v;
                    nv += 1;
                };
            }
            std.mem.sortUnstable(V, order[0..nv], r.weight, struct {
                fn less(w: []f32, a: V, b: V) bool {
                    return if (w[a] != w[b]) w[a] > w[b] else a < b;
                }
            }.less);
            var failed = false;
            const renamed = try s.fill(V, f.n, none);
            var x: Exchange = .{ .r = &r, .conf = conf, .kept = &kept, .reg = reg, .short = short, .gain = gain, .room = room, .had = try s.take(V, f.n), .out = try s.take(V, f.n) };
            const lost = try s.take(V, f.n);
            var nl: usize = 0;
            for (order[0..nv]) |v| {
                if (next[v] != none) {
                    var best = r.pick(T, conf, reg, used.*, &asked, v, next);
                    if (best == no_reg) best = x.make(used.*, v, next);
                    if (best != no_reg) {
                        used.* |= @as(u64, 1) << @intCast(best);
                        var m = v;
                        while (m != none) : (m = next[m]) {
                            x.give(best, m);
                        }
                        continue;
                    }
                }
                // Alone, or no register is free for all of them.
                var m = v;
                while (m != none) : (m = next[m]) {
                    const best = r.pick(T, conf, reg, used.*, &asked, m, null);
                    if (best == no_reg) {
                        if (short[m]) return error.Unsupported;
                        lost[nl] = m;
                        nl += 1;
                        continue;
                    }
                    used.* |= @as(u64, 1) << @intCast(best);
                    x.give(best, m);
                }
            }
            // First those that save the most: others may leave for them.
            std.mem.sortUnstable(V, lost[0..nl], gain, struct {
                fn more(w: []f32, a: V, b: V) bool {
                    return if (w[a] != w[b]) w[a] > w[b] else a < b;
                }
            }.more);
            for (lost[0..nl]) |m| {
                const best = x.make(used.*, m, null);
                if (best != no_reg) {
                    used.* |= @as(u64, 1) << @intCast(best);
                    x.give(best, m);
                    continue;
                }
                failed = true;
                try spill(f, slot, short, renamed, m, uses[first[m]..first[m + 1]]);
            }
            for (x.out[0..x.nout]) |m| {
                const best = r.pick(T, conf, reg, used.*, &asked, m, null);
                if (best == no_reg) {
                    failed = true;
                    try spill(f, slot, short, renamed, m, uses[first[m]..first[m + 1]]);
                    continue;
                }
                used.* |= @as(u64, 1) << @intCast(best);
                x.give(best, m);
            }
            // It stays in `s` as long as the registers.
            live.* = .{ .pos = pos, .start = start, .end = end, .seg = r.seg, .segs = r.segs };
            for (r.busy[0..T.regs], live.busy[0..T.regs]) |from_, *to| to.* = from_;
            return !failed;
        }

        /// A value that is used in many places finds no register when something small is in the way in
        /// each: those leave one register if they save less together.
        const Exchange = struct {
            r: *Ra,
            conf: T.Config,
            kept: *const [T.regs][]const u64,
            reg: []u8,
            short: []const bool,
            gain: []const f32,
            /// All zero between calls.
            room: []u64,
            /// All that got a register so far.
            had: []V,
            nhad: usize = 0,
            /// Those that had to leave.
            out: []V,
            nout: usize = 0,
            tries: u32 = 0,

            /// Each costs a look at all values.
            const max_tries = 48;
            /// What is not worth a look.
            const least = 6;

            fn give(x: *Exchange, g: u8, v: V) void {
                x.reg[v] = g;
                x.r.take(g, v);
                x.had[x.nhad] = v;
                x.nhad += 1;
            }
            fn overlaps(x: *const Exchange, v: V) bool {
                return !x.r.apartFrom(x.room, v);
            }
            /// A register for `v0`, or for all that share with it.
            fn make(x: *Exchange, used: u64, v0: V, next: ?[]const V) u8 {
                const r = x.r;
                const ty = r.f.insts[v0].ty;
                var all: f32 = 0;
                var m = v0;
                while (m != none) : (m = if (next) |n| n[m] else none) all += x.gain[m];
                if (all < least or x.tries == max_tries) return no_reg;
                x.tries += 1;
                m = v0;
                while (m != none) : (m = if (next) |n| n[m] else none) {
                    var k = r.seg[m];
                    while (k != none) : (k = r.segs[k].next) {
                        var w = r.segs[k].start >> 6;
                        while (w <= r.segs[k].end >> 6) : (w += 1) x.room[w] |= Ra.mask(r.segs[k], w);
                    }
                }
                const from: u8 = if (ty.isSse()) T.vec else 0;
                var cost: [T.regs]f32 = @splat(std.math.floatMax(f32));
                for (from..from + T.vec) |g| {
                    if (!T.allowed(@intCast(g), ty)) continue;
                    const saved = if (from != 0) (x.conf.saved_sse >> @intCast(g - T.vec)) & 1 else (x.conf.saved_gp >> @intCast(g)) & 1;
                    m = v0;
                    while (m != none and r.apartFrom(x.kept[g], m)) m = if (next) |n| n[m] else none;
                    if (m == none) cost[g] = if (saved != 0 and (used >> @intCast(g)) & 1 == 0) 1.5 else 0;
                }
                for (x.had[0..x.nhad]) |v| {
                    const g = x.reg[v];
                    if (g == no_reg or cost[g] >= all or !x.overlaps(v)) continue;
                    cost[g] += if (x.short[v]) all else x.gain[v];
                }
                var best: u8 = no_reg;
                for (cost, 0..) |c, g| if (c < all and (best == no_reg or c < cost[best])) {
                    best = @intCast(g);
                };
                if (best != no_reg) {
                    // Each of them stands in the list once.
                    var n: usize = 0;
                    for (x.had[0..x.nhad]) |v| {
                        if (x.reg[v] == best and x.overlaps(v)) {
                            r.giveBack(best, v);
                            x.reg[v] = no_reg;
                            x.out[x.nout] = v;
                            x.nout += 1;
                            continue;
                        }
                        x.had[n] = v;
                        n += 1;
                    }
                    x.nhad = n;
                }
                m = v0;
                while (m != none) : (m = if (next) |n| n[m] else none) {
                    var k = r.seg[m];
                    while (k != none) : (k = r.segs[k].next) @memset(x.room[r.segs[k].start >> 6 .. (r.segs[k].end >> 6) + 1], 0);
                }
                return best;
            }
        };

        /// The constant `v`, where it was already made right before the end of a block.
        fn ready(f: *const Func, short: []const bool, end: V, v: V) ?V {
            const d = &f.insts[v];
            var c = f.insts[end].prev;
            while (c != none and short[c]) : (c = f.insts[c].prev) {
                const i = &f.insts[c];
                if (i.op != .iconst and i.op != .sym) break;
                if (i.op == d.op and i.ty == d.ty and i.imm == d.imm and i.aux == d.aux and i.a == d.a) return c;
            }
            return null;
        }

        /// Whether a block that hands `v` on makes so many constants at its end that one more could
        /// find no register: this one waits in memory then, where the copies read it. A call that has
        /// it on the stack is the same.
        fn crowded(f: *const Func, short: []const bool, renamed: []const V, v: V, uses: anytype) bool {
            var many = false;
            for (uses) |use| {
                const u: @TypeOf(use) = .{ .v = if (renamed[use.v] != none) renamed[use.v] else use.v, .k = use.k };
                if (T.isDirect(f, u.v, u.k)) return false;
                const end = switch (f.insts[u.v].op) {
                    .phi => f.term(f.preds(f.insts[u.v].block)[u.k]),
                    .call => if (u.k > 0 and @as(ir.Loc, @bitCast(f.args(u.v)[2 * (u.k - 1) + 1])).kind == .stack) u.v else continue,
                    else => continue,
                };
                var n: u32 = 0;
                var c = f.insts[end].prev;
                while (c != none and short[c] and (f.insts[c].op == .iconst or f.insts[c].op == .sym)) : (c = f.insts[c].prev) n += 1;
                if (n >= 3 and ready(f, short, end, v) == null) many = true;
            }
            return many;
        }

        /// `v` moves to the stack: written once where it is made, read into a short range at each use.
        fn spill(f: *Func, slot: []u32, short: []bool, renamed: []V, v: V, uses: anytype) Error!void {
            const ty = f.insts[v].ty;
            const again = (f.insts[v].op == .iconst or f.insts[v].op == .sym) and !crowded(f, short, renamed, v, uses);
            if (!again) {
                const size = @max(ty.size(), f.ptr.size());
                slot[v] = try f.newSlot(size, @intCast(@ctz(size)));
            }
            var prev: V = none;
            var made: V = none;
            var kept = false;
            for (uses) |use| {
                // The user may have been spilled in this round too.
                const u: @TypeOf(use) = .{ .v = if (renamed[use.v] != none) renamed[use.v] else use.v, .k = use.k };
                if (T.isDirect(f, u.v, u.k)) {
                    kept = true;
                    continue;
                }
                const op = f.insts[u.v].op;
                if (op == .callres) continue;
                // Copies read the stack themselves.
                if (!again and (op == .phi or op == .ret or (op == .call and u.k > 0))) continue;
                if (u.v == prev and op != .phi) {
                    f.operand(u.v, u.k).?.* = made;
                    continue;
                }
                var at = u.v;
                if (op == .phi) {
                    at = f.term(f.preds(f.insts[u.v].block)[u.k]);
                    // One for all the places that get this constant on the way out of the block.
                    if (again) if (ready(f, short, at, v)) |c| {
                        f.operand(u.v, u.k).?.* = c;
                        continue;
                    };
                }
                var i: ir.Inst = if (again) f.insts[v] else .{ .op = .reload, .ty = ty, .aux = v };
                i.prev = none;
                i.next = none;
                const c = try f.make(i);
                f.linkBefore(at, c);
                f.insts[c].loc = f.insts[at].loc;
                short[c] = true;
                f.operand(u.v, u.k).?.* = c;
                prev = u.v;
                made = c;
            }
            if (again) {
                // Users that read the constant itself still need it.
                if (!kept) f.remove(v);
                return;
            }
            if (f.insts[v].op == .phi or f.insts[v].op == .param) return; // the copies write the stack
            if (f.insts[v].op == .reload) return error.Unsupported;
            // The instruction keeps its place under a new name; `v` is the spilled value.
            const d = try f.make(f.insts[v]);
            renamed[v] = d;
            const b = f.insts[v].block;
            const pv = f.insts[v].prev;
            const nx = f.insts[v].next;
            if (pv != none) f.insts[pv].next = d else f.blocks[b].first = d;
            if (nx != none) f.insts[nx].prev = d else f.blocks[b].last = d;
            f.insts[v] = .{ .op = .nop, .ty = ty };
            short[d] = true;
            var after = d;
            if (f.insts[d].op == .call or f.insts[d].op == .callres) {
                // The other results stay right behind their call.
                var q = nx;
                while (q != none and f.insts[q].op == .callres) : (q = f.insts[q].next) {
                    if (f.insts[d].op == .call) f.insts[q].a = d;
                    after = q;
                }
            }
            const st = try f.make(.{ .op = .spill, .ty = ty, .a = d, .aux = v, .loc = f.insts[d].loc });
            f.linkAfter(after, st);
        }
    };
}
