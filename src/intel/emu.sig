//! An emulator of Intel's execution units: it runs the encoded bytes of a
//! compute kernel (eu.sig's instructions, Gen8 to Gen12 Xe-LP), a thread
//! group at a time. For tests: a backend's code runs here, on the CPU,
//! before it runs on a GPU.
//!
//! Written from Intel's PRMs (EU chapters of Broadwell's volumes 2b and 7,
//! Ice Lake's and DG1's volume 9), not from the backend. Where the PRM
//! leaves something undefined or forbids it, the emulator stops with a trap
//! and says where, rather than guess what a chip would do:
//! - a destination narrower than the execution type without its stride, a
//!   region over two registers, a 32x32-bit multiply on Gen11 and 12;
//! - on Gen12, a register read or written before the software scoreboard
//!   says that what is in flight is done. An instruction none of whose
//!   channels run does not wait (Wa_1407528679), so its waits do not count;
//! - a channel left waiting at an address the thread jumped over;
//! - an access outside a surface (the chip reads 0 and drops writes).
//!
//! An instruction whose operands take more than one register runs as the
//! hardware does, in two halves: the second half sees what the first wrote.
//! The extended math functions are given errors as large as the PRM allows
//! (Options.exact_math turns that off).

const std = @import("std");
const eu = @import("eu.sig");
const Gen = eu.Gen;
const Inst = eu.Inst;
const Type = eu.Type;
const Operand = eu.Operand;

pub const What = enum {
    none,
    /// not an instruction, or one the emulator does not know
    bad_instruction,
    /// a region or type combination the PRM forbids
    bad_region,
    /// a message the emulator does not know
    bad_message,
    out_of_bounds,
    misaligned,
    /// Gen12: an operand still in flight (the scoreboard does not cover it)
    hazard,
    /// channels waiting at an address nobody comes to
    lost_channels,
    /// threads waiting at a barrier others never reach
    deadlock,
    /// more instructions than Options.budget
    too_long,
};

pub const Trap = struct {
    what: What = .none,
    /// the instruction's byte offset
    ip: u32 = 0,
    thread: u32 = 0,
    /// the register, or the surface
    where: u32 = 0,
    offset: u64 = 0,
};

pub const Error = error{Trap};

pub const Options = struct {
    exact_math: bool = false,
    budget: u64 = 1 << 32,
    /// A broken GPU, for the tests of what notices one: the last bit of
    /// every float product is wrong.
    wrong_floats: bool = false,
};

pub const Stats = struct { instructions: u64 = 0, sends: u64 = 0, sync: u64 = 0, threads: u64 = 0 };

/// Shared local memory's binding table index.
pub const BTI_SLM = 0xfe;

pub const Group = struct {
    gen: Gen,
    /// the kernel, decoded
    code: []const Inst,
    /// the memory behind each binding table index (writes land here)
    surfaces: []const []u8,
    slm: []u8,
    threads: []Thread,
    options: Options = .{},
    trap: *Trap,
    stats: *Stats,

    /// Runs every thread to its end.
    pub fn run(g: *Group) Error!void {
        var left = g.threads.len;
        var arrived: usize = 0;
        while (left != 0) {
            var moved = false;
            for (g.threads, 0..) |*t, ix| {
                if (t.state == .done) continue;
                if (t.state == .waiting) {
                    if (t.notified == 0) continue;
                    t.notified -= 1;
                    t.state = .running;
                    t.step();
                }
                moved = true;
                while (t.state == .running) {
                    try g.step(t, @intCast(ix));
                    if (t.signalled) {
                        t.signalled = false;
                        arrived += 1;
                        if (arrived == g.threads.len) {
                            arrived = 0;
                            for (g.threads) |*x| x.notified += 1;
                        }
                    }
                }
                if (t.state == .done) left -= 1;
            }
            if (!moved) return g.stop(&g.threads[0], 0, .deadlock, 0, 0);
        }
    }

    fn stop(g: *Group, t: *const Thread, ix: u32, what: What, where: u32, offset: u64) Error {
        g.trap.* = .{ .what = what, .ip = t.ip, .thread = ix, .where = where, .offset = offset };
        return error.Trap;
    }

    fn step(g: *Group, t: *Thread, ix: u32) Error!void {
        const at = t.ip / 16;
        if (at >= g.code.len) return g.stop(t, ix, .bad_instruction, 0, t.ip);
        const in = &g.code[at];
        g.stats.instructions += 1;
        if (g.stats.instructions > g.options.budget) return g.stop(t, ix, .too_long, 0, 0);
        var x = Exec{ .g = g, .t = t, .ix = ix, .in = in };
        x.go() catch return g.stop(t, ix, x.why, x.where, x.offset);
    }
};

/// Channels that ended (HALT past the program) or were never dispatched.
const NEVER: u32 = 0xffff_ffff;

pub const Thread = struct {
    r: [128][32]u8 align(32) = undefined,
    a0: [16]u16 = [_]u16{0xeeee} ** 16,
    f: [2]u32 = .{ 0xdddd_dddd, 0xdddd_dddd },
    acc: [2][32]u8 align(32) = undefined,
    cr0: u32 = 0,
    ip: u32 = 0,
    /// each channel's own instruction pointer (PcIP)
    pc: [16]u32 = [_]u32{0} ** 16,
    state: enum { running, waiting, done } = .running,
    notified: u32 = 0,
    signalled: bool = false,
    score: Score = .{},

    fn step(t: *Thread) void {
        for (&t.pc) |*p| if (p.* == t.ip) {
            p.* += 16;
        };
        t.ip += 16;
    }

    /// A thread as the hardware starts it: `mask` the channels dispatched,
    /// `payload` what is loaded from r0 on.
    pub fn start(t: *Thread, mask: u32, payload: []const u8) void {
        t.* = .{};
        // (registers hold anything at first)
        for (&t.r, 0..) |*reg, n| {
            const w: *[8]u32 = @ptrCast(@alignCast(reg));
            for (w, 0..) |*x, i| x.* = 0xa5a5_0000 +% @as(u32, @intCast(n * 8 + i)) *% 0x0101_0101;
        }
        for (&t.acc) |*a| @memset(a, 0xcd);
        const all = std.mem.sliceAsBytes(t.r[0..]);
        @memcpy(all[0..payload.len], payload);
        // (channels' own instruction pointers)
        for (&t.pc, 0..) |*p, c| p.* = if ((mask >> @intCast(c)) & 1 != 0) 0 else NEVER;
    }
};

/// Gen12's scoreboard, as the program's annotations drive it. In-order
/// instructions are numbered; a token stands for one message.
const Score = struct {
    /// in-order instructions issued, and up to which they are known done
    issued: u32 = 0,
    done: u32 = 0,
    /// each register's last in-order writer and reader (numbers, 0: none)
    writer: [REGS]u32 = [_]u32{0} ** REGS,
    reader: [REGS]u32 = [_]u32{0} ** REGS,
    /// the tokens still to write, or to read, each register
    writes: [REGS]u16 = [_]u16{0} ** REGS,
    reads: [REGS]u16 = [_]u16{0} ** REGS,

    /// GRFs, the address register, the accumulators
    const REGS = 128 + 2;
    const A0 = 128;
    const ACC = 129;

    fn finish(s: *Score, tokens: u16, written: bool) void {
        for (&s.writes, &s.reads) |*w, *r| {
            if (written) w.* &= ~tokens;
            r.* &= ~tokens;
        }
    }
};

const Fail = error{Fail};

/// A channel's value: the integer, or the float's bits (f32 always).
const Val = struct { i: i64 = 0, f: u32 = 0 };

const Exec = struct {
    g: *Group,
    t: *Thread,
    ix: u32,
    in: *const Inst,
    why: What = .bad_instruction,
    where: u32 = 0,
    offset: u64 = 0,

    fn fail(x: *Exec, why: What, where: u32, offset: u64) Fail {
        x.why = why;
        x.where = where;
        x.offset = offset;
        return error.Fail;
    }

    fn channels(x: *const Exec) u6 {
        return @as(u6, 1) << x.in.exec;
    }
    fn first(x: *const Exec) u6 {
        return @as(u6, x.in.group) * 4;
    }

    /// The channels at this instruction (NoMask: every one), before
    /// predication; bit n for the instruction's nth.
    fn here(x: *const Exec) u32 {
        const n = x.channels();
        if (x.in.nomask) return @truncate((@as(u64, 1) << n) - 1);
        var m: u32 = 0;
        for (0..n) |c| {
            const ch = c + x.first();
            if (ch < 16 and x.t.pc[ch] == x.t.ip) m |= @as(u32, 1) << @intCast(c);
        }
        return m;
    }

    /// PMask: the predicate for each of the instruction's channels.
    fn predicate(x: *Exec) Fail!u32 {
        const in = x.in;
        const n = x.channels();
        const every: u32 = @truncate((@as(u64, 1) << n) - 1);
        if (in.pred == 0) return every;
        const flags: u32 = @truncate((((@as(u64, x.t.f[1]) << 32) | x.t.f[0]) >> (@as(u6, in.flag) * 16)) >> x.first());
        const bits = if (in.pred_inv) ~flags else flags;
        const width: u6 = switch (in.pred) {
            eu.Pred.normal => 1,
            eu.Pred.any8h, eu.Pred.all8h => 8,
            eu.Pred.any16h, eu.Pred.all16h => 16,
            else => return x.fail(.bad_instruction, in.pred, 0),
        };
        if (width == 1) return bits & every;
        // (a group control looks at whole groups of the flag, whatever the
        // execution size: PRM, "Predicate Control")
        const any = in.pred == eu.Pred.any8h or in.pred == eu.Pred.any16h;
        var m: u32 = 0;
        var c: u6 = 0;
        while (c < n) : (c += 1) {
            const group: u5 = @intCast(c / width * width);
            const mask: u32 = @truncate((@as(u64, 1) << width) - 1);
            const f = (bits >> group) & mask;
            if (if (any) f != 0 else f == mask) m |= @as(u32, 1) << @intCast(c);
        }
        return m;
    }

    fn go(x: *Exec) Fail!void {
        const in = x.in;
        const t = x.t;
        const form = eu.form(in.op);
        switch (form) {
            .none => {
                if (in.op == .illegal) return x.fail(.bad_instruction, 0, 0);
                return x.next();
            },
            .branch1, .branch2, .jump => return x.branch(),
            else => {},
        }
        const live = x.here();
        const mask = live & try x.predicate();
        // (sel's predicate picks an operand: it runs either way)
        if (x.g.gen == .gen12) try x.scoreboard((if (in.op == .sel) live else mask) != 0);
        switch (form) {
            .sync => {
                x.g.stats.sync += 1;
                if (in.cond == eu.Sync.bar) {
                    if (x.g.gen != .gen12) return x.fail(.bad_instruction, 0, 0);
                    t.state = .waiting;
                    return;
                }
                return x.next();
            },
            .wait => {
                t.state = .waiting;
                return;
            },
            .send, .sends => {
                try x.send(mask);
                if (t.state == .running) x.next();
                return;
            },
            else => {},
        }
        try x.alu(mask);
        x.next();
    }

    /// To the next instruction; the channels here come along.
    fn next(x: *Exec) void {
        x.t.step();
    }

    // ── Flow (each instruction's pseudocode in the PRM) ──

    fn branch(x: *Exec) Fail!void {
        const in = x.in;
        const t = x.t;
        const g12 = x.g.gen == .gen12;
        if (g12) try x.scoreboard(true);
        const ip = t.ip;
        const jip = ip +% @as(u32, @bitCast(in.jip));
        const uip = ip +% @as(u32, @bitCast(in.uip));
        const live = x.here();
        const on = live & try x.predicate();
        if (in.op == .jmpi) {
            // (the thread goes, every channel with it)
            if (!in.nomask or in.exec != 0) return x.fail(.bad_instruction, 0, 0);
            const to = if (on != 0) jip else ip + 16;
            for (&t.pc) |*p| if (p.* == ip) {
                p.* = to;
            };
            t.ip = to;
            return;
        }
        if (in.nomask or in.exec < 3 or in.exec > 4 or in.group != 0) return x.fail(.bad_instruction, 0, 0);
        const after = ip + 16;
        var stay: u32 = after;
        switch (in.op) {
            .@"if" => {
                x.go2(live, on, after, jip);
                stay = jip;
            },
            .@"else" => {
                // with branch control: to JIP, inside the else block
                if (in.pred != 0) return x.fail(.bad_instruction, 0, 0);
                x.go2(live, live, if (in.ctrl28) jip else uip, 0);
                stay = jip;
            },
            .endif => {
                if (in.pred != 0) return x.fail(.bad_instruction, 0, 0);
                x.go2(live, live, after, 0);
                stay = jip;
            },
            .@"while" => {
                x.go2(live, on, jip, after);
                if (on != 0) {
                    try x.jump(jip);
                    return;
                }
            },
            .@"break" => {
                // UIP names the loop's WHILE, as cont's does; the channels
                // leave the loop, so they wait past it
                const w = uip / 16;
                if (w >= x.g.code.len or x.g.code[w].op != .@"while") return x.fail(.bad_instruction, 0, uip);
                x.go2(live, on, uip + 16, after);
                stay = jip;
            },
            .cont => {
                const w = uip / 16;
                if (w >= x.g.code.len or x.g.code[w].op != .@"while") return x.fail(.bad_instruction, 0, uip);
                x.go2(live, on, uip, after);
                stay = jip;
            },
            .halt => {
                // UIP must name a HALT (or this is that last one)
                const h = uip / 16;
                if (h != ip / 16 + 1 and (h >= x.g.code.len or x.g.code[h].op != .halt)) return x.fail(.bad_instruction, 0, uip);
                x.go2(live, on, uip, after);
                stay = jip;
            },
            .goto => {
                if (in.ctrl28) x.go2(live, on, uip, after) else x.go2(live, on, after, uip);
                if (in.ctrl28 and x.all(uip)) stay = uip else stay = jip;
            },
            .join => {
                x.go2(live, live, after, 0);
                stay = jip;
            },
            else => return x.fail(.bad_instruction, 0, 0),
        }
        // some channel goes on with the next instruction, or the thread
        // jumps
        for (t.pc) |p| if (p == after) return x.jump(after);
        try x.jump(stay);
    }

    fn all(x: *const Exec, ip: u32) bool {
        for (x.t.pc) |p| if (p != ip and p != NEVER) return false;
        return true;
    }

    /// Sends the channels in `on` to `a`, the others here to `b`.
    fn go2(x: *Exec, live: u32, on: u32, a: u32, b: u32) void {
        for (&x.t.pc, 0..) |*p, c| {
            const bit = @as(u32, 1) << @intCast(c);
            if (live & bit == 0) continue;
            p.* = if (on & bit != 0) a else b;
        }
    }

    /// Moves the thread's instruction pointer. Going forward it must not
    /// pass an address where channels wait.
    fn jump(x: *Exec, to: u32) Fail!void {
        const from = x.t.ip;
        for (x.t.pc) |p| {
            if (p == NEVER) continue;
            if (to > from and p > from and p < to) return x.fail(.lost_channels, 0, p);
            if (to <= from and p > from) continue; // (left the loop already)
        }
        if (to == from) return x.fail(.too_long, 0, to);
        x.t.ip = to;
    }

    // ── Gen12's software scoreboard ──

    const Span = struct {
        lo: u32,
        hi: u32,
        fn regs(first_reg: u32, n: u32) Span {
            return .{ .lo = first_reg, .hi = first_reg + n };
        }
    };

    fn span(x: *Exec, o: *const Operand, is_dst: bool, n: u32) Fail!?Span {
        if (o.file == .imm) return null;
        if (o.file == .arf) {
            return switch (o.nr & 0xf0) {
                eu.Arf.a0 => Span.regs(Score.A0, 1),
                eu.Arf.acc0 => Span.regs(Score.ACC, 1),
                else => null, // (flags and the rest: the hardware's own scoreboard)
            };
        }
        if (o.indirect) {
            // the registers the channels read
            var lo: u32 = 128;
            var hi: u32 = 0;
            for (0..n) |c| {
                const at = try x.address(o, @intCast(c), n);
                lo = @min(lo, at / 32);
                hi = @max(hi, (at + o.ty.bytes() - 1) / 32 + 1);
            }
            return .{ .lo = lo, .hi = hi };
        }
        const size: u32 = o.ty.bytes();
        var last: u32 = undefined;
        if (is_dst) {
            last = o.sub + (n - 1) * stride(o.region.hs) * size + size - 1;
        } else {
            const at = try x.address(o, n - 1, n);
            last = at + size - 1 - @as(u32, o.nr) * 32;
        }
        return Span.regs(o.nr, last / 32 + 1);
    }

    fn scoreboard(x: *Exec, runs: bool) Fail!void {
        const in = x.in;
        const s = &x.t.score;
        const ooo = eu.outOfOrder(in.op);
        const p = eu.Swsb.parts(in.swsb, ooo);
        const is_sync = in.op == .sync;
        if (runs) {
            // what the annotation waits for
            if (p.dist != 0) s.done = @max(s.done, (s.issued + 1) -| p.dist);
            const bit = @as(u16, 1) << p.id;
            switch (p.mode) {
                .none => {},
                .dst => s.finish(bit, true),
                .src => s.finish(bit, false),
                .set => {
                    if (!ooo) return x.fail(.bad_instruction, p.id, 0);
                    // (a token in use is waited for before it is given)
                    s.finish(bit, true);
                },
            }
            if (is_sync and (in.cond == eu.Sync.allwr or in.cond == eu.Sync.allrd)) {
                const m: u16 = if (in.src[0].file == .imm) @truncate(in.src[0].imm) else 0xffff;
                s.finish(m, in.cond == eu.Sync.allwr);
            }
        }
        if (is_sync) return;
        const number = if (ooo) 0 else s.issued + 1;
        const token: u16 = if (ooo and p.mode == .set) @as(u16, 1) << p.id else 0;
        if (!runs) {
            // (one that does nothing meets no hazard, but counts)
            if (!ooo) s.issued = number;
            return;
        }
        if (ooo and token == 0 and !in.eot) return x.fail(.hazard, 0xffff, 0);
        const n: u32 = x.channels();
        var srcs: [3]?Span = .{ null, null, null };
        var dst: ?Span = null;
        const f = eu.form(in.op);
        switch (f) {
            .send => {
                const m = Message.of(in);
                if (in.src[0].file == .grf) srcs[0] = Span.regs(in.src[0].nr, m.mlen);
                if (in.src[1].file == .grf and m.ex_mlen != 0) srcs[1] = Span.regs(in.src[1].nr, m.ex_mlen);
                if (in.dst.file == .grf and m.rlen != 0) dst = Span.regs(in.dst.nr, m.rlen);
            },
            .one, .two, .three => {
                const k: usize = if (f == .one) 1 else if (f == .two) 2 else 3;
                for (0..k) |i| srcs[i] = try x.span(&in.src[i], false, n);
                for (0..k) |i| if (in.src[i].indirect) try x.read(Score.A0);
                dst = try x.span(&in.dst, true, n);
            },
            else => {},
        }
        for (srcs) |s0| if (s0) |r| {
            for (r.lo..r.hi) |reg| try x.read(reg);
        };
        if (dst) |d| for (d.lo..d.hi) |reg| {
            if (reg >= Score.REGS) return x.fail(.bad_region, @intCast(reg), 0);
            if (s.writer[reg] > s.done or s.writes[reg] != 0 or s.reads[reg] != 0) return x.fail(.hazard, @intCast(reg), 1);
            // (an out-of-order write may overtake an in-order read)
            if (ooo and s.reader[reg] > s.done) return x.fail(.hazard, @intCast(reg), 2);
        };
        // now in flight
        if (!ooo) s.issued = number;
        for (srcs) |s0| if (s0) |r| {
            for (r.lo..r.hi) |reg| {
                if (ooo) s.reads[reg] |= token else s.reader[reg] = number;
            }
        };
        if (dst) |d| for (d.lo..d.hi) |reg| {
            if (ooo) s.writes[reg] |= token else s.writer[reg] = number;
        };
    }

    fn read(x: *Exec, reg: usize) Fail!void {
        const s = &x.t.score;
        if (reg >= Score.REGS) return x.fail(.bad_region, @intCast(reg), 0);
        if (s.writer[reg] > s.done or s.writes[reg] != 0) return x.fail(.hazard, @intCast(reg), 0);
    }

    // ── Operands ──

    fn stride(hs: u2) u32 {
        return switch (hs) {
            0 => 0,
            1 => 1,
            2 => 2,
            3 => 4,
        };
    }
    fn vstride(vs: u4) u32 {
        return if (vs == 0) 0 else @as(u32, 1) << @intCast(vs - 1);
    }

    /// Channel c's byte in the register file.
    fn address(x: *Exec, o: *const Operand, c: u32, n: u32) Fail!u32 {
        const g = o.region;
        const size: u32 = o.ty.bytes();
        if (o.indirect) {
            const base = o.sub >> 1;
            if (g.vs == 15) {
                // VxH: a width of 1, every channel its own address
                if (g.w != 0) return x.fail(.bad_region, o.nr, 1);
                const at = @as(i32, x.t.a0[(base + c) & 15]) + o.off;
                if (at < 0 or at + @as(i32, @intCast(size)) > 4096) return x.fail(.bad_region, 0, @bitCast(@as(i64, at)));
                return @intCast(at);
            }
            if (!g.isScalar()) return x.fail(.bad_region, o.nr, 2);
            const at = @as(i32, x.t.a0[base]) + o.off;
            if (at < 0 or at + @as(i32, @intCast(size)) > 4096) return x.fail(.bad_region, 0, @bitCast(@as(i64, at)));
            return @intCast(at);
        }
        if (g.vs == 15 or g.vs > 6 or g.w > 4) return x.fail(.bad_region, o.nr, 3);
        const w: u32 = @as(u32, 1) << g.w;
        if (w > n and n > 1) return x.fail(.bad_region, o.nr, 4);
        const at = @as(u32, o.nr) * 32 + o.sub + (c / w * vstride(g.vs) + (c % w) * stride(g.hs)) * size;
        if (at % size != 0) return x.fail(.bad_region, o.nr, 5);
        if (at + size > 4096) return x.fail(.bad_region, o.nr, 6);
        return at;
    }

    fn raw(x: *Exec, o: *const Operand, c: u32, n: u32) Fail!u64 {
        const size: usize = o.ty.bytes();
        switch (o.file) {
            .imm => switch (o.ty) {
                .uv => return (o.imm >> @intCast(4 * (c & 7))) & 0xf,
                .v => return @bitCast(@as(i64, @as(i4, @bitCast(@as(u4, @truncate(o.imm >> @intCast(4 * (c & 7)))))))),
                else => return o.imm,
            },
            .grf => {
                const at = try x.address(o, c, n);
                const bytes = std.mem.sliceAsBytes(x.t.r[0..]);
                return load(bytes[at..], size);
            },
            .arf => {
                const g = o.region;
                const w: u32 = @as(u32, 1) << g.w;
                const el = c / w * vstride(g.vs) + (c % w) * stride(g.hs);
                const at = o.sub + el * @as(u32, @intCast(size));
                const n4 = o.nr & 0xf;
                switch (o.nr & 0xf0) {
                    eu.Arf.a0 => {
                        const b = std.mem.sliceAsBytes(x.t.a0[0..]);
                        if (at + size > b.len) return x.fail(.bad_region, o.nr, 0);
                        return load(b[at..], size);
                    },
                    eu.Arf.f0 => {
                        const b = std.mem.sliceAsBytes(x.t.f[0..]);
                        const y = @as(u32, n4) * 4 + at;
                        if (y + size > b.len) return x.fail(.bad_region, o.nr, 0);
                        return load(b[y..], size);
                    },
                    eu.Arf.cr0 => {
                        if (at != 0 or size != 4) return x.fail(.bad_region, o.nr, 0);
                        return x.t.cr0;
                    },
                    else => return x.fail(.bad_region, o.nr, 0),
                }
            },
        }
    }

    fn load(b: []const u8, size: usize) u64 {
        var v: u64 = 0;
        for (0..size) |i| v |= @as(u64, b[i]) << @intCast(8 * i);
        return v;
    }

    fn flushes(x: *const Exec, ty: Type) bool {
        // cr0.0: bit 7 single, bit 10 half precision denormals kept
        const bit: u5 = if (ty == .hf) 10 else 7;
        return (x.t.cr0 >> bit) & 1 == 0;
    }

    fn flush(x: *const Exec, bits: u32) u32 {
        if (bits & 0x7f80_0000 == 0 and x.flushes(.f)) return bits & 0x8000_0000;
        return bits;
    }

    /// A source with its modifiers, as the execution type sees it.
    fn value(x: *Exec, i: usize, c: u32, n: u32, float: bool) Fail!Val {
        const o = &x.in.src[i];
        const u = try x.raw(o, c, n);
        if (o.ty.isFloat()) {
            var b: u32 = switch (o.ty) {
                .f => @truncate(u),
                .hf => halfToSingle(@truncate(u), x.flushes(.hf)),
                else => return x.fail(.bad_instruction, 0, 0),
            };
            b = x.flush(b);
            if (o.abs) b &= 0x7fff_ffff;
            if (o.neg) b ^= 0x8000_0000;
            return .{ .f = b };
        }
        var v: i64 = switch (o.ty) {
            .ub => @as(u8, @truncate(u)),
            .uw => @as(u16, @truncate(u)),
            .ud => @as(u32, @truncate(u)),
            .uq, .q => @bitCast(u),
            .b => @as(i8, @bitCast(@as(u8, @truncate(u)))),
            .w => @as(i16, @bitCast(@as(u16, @truncate(u)))),
            .d => @as(i32, @bitCast(@as(u32, @truncate(u)))),
            .uv, .v => @bitCast(u),
            else => unreachable,
        };
        const logic = switch (x.in.op) {
            .@"and", .@"or", .xor, .not => true,
            else => false,
        };
        if (logic) {
            if (o.abs) return x.fail(.bad_region, o.nr, 7);
            if (o.neg) v = ~v;
        } else {
            if (o.abs) v = if (v < 0) -%v else v;
            if (o.neg) v = -%v;
        }
        // (an integer source of a float operation is converted)
        if (float) return .{ .i = v, .f = intToSingle(v, x.rounding()) };
        return .{ .i = v };
    }

    const Rounding = enum { rne, ru, rd, rz };
    fn rounding(x: *const Exec) Rounding {
        // cr0.0 bits 4..5
        return @fromBackingInt(@intCast(@as(u2, @truncate(x.t.cr0 >> 4))));
    }

    /// Writes channel c's result.
    fn store(x: *Exec, c: u32, v: Val, float: bool) Fail!void {
        const o = &x.in.dst;
        if (o.isNull()) return;
        const size: usize = o.ty.bytes();
        const u: u64 = blk: {
            if (o.ty.isFloat()) {
                var b = if (float) v.f else intToSingle(v.i, x.rounding());
                if (x.in.sat) {
                    const y: f32 = @bitCast(b);
                    b = if (!(y > 0)) 0 else if (y > 1) @as(u32, @bitCast(@as(f32, 1))) else b;
                }
                if (o.ty == .f) break :blk b;
                if (o.ty != .hf) return x.fail(.bad_instruction, 0, 0);
                var h = singleToHalf(b, x.rounding());
                if (x.flushes(.hf) and h & 0x7c00 == 0) h &= 0x8000;
                break :blk h;
            }
            var i = v.i;
            if (float) i = singleToInt(v.f, o.ty) else if (x.in.sat) i = std.math.clamp(i, limits(o.ty)[0], limits(o.ty)[1]);
            break :blk @bitCast(i);
        };
        const at = @as(u32, o.sub) + c * stride(o.region.hs) * @as(u32, @intCast(size));
        const bytes: []u8 = switch (o.file) {
            .grf => std.mem.sliceAsBytes(x.t.r[0..])[@as(usize, o.nr) * 32 ..],
            .imm => return x.fail(.bad_region, 0, 0),
            .arf => switch (o.nr & 0xf0) {
                eu.Arf.a0 => std.mem.sliceAsBytes(x.t.a0[0..]),
                eu.Arf.f0 => std.mem.sliceAsBytes(x.t.f[0..])[@as(usize, o.nr & 0xf) * 4 ..],
                eu.Arf.acc0 => std.mem.sliceAsBytes(x.t.acc[0..])[@as(usize, o.nr & 0xf) * 32 ..],
                eu.Arf.cr0 => {
                    if (at != 0 or size != 4) return x.fail(.bad_region, o.nr, 0);
                    x.t.cr0 = @truncate(u);
                    return;
                },
                else => return x.fail(.bad_region, o.nr, 0),
            },
        };
        if (at + size > bytes.len) return x.fail(.bad_region, o.nr, at);
        for (0..size) |i| bytes[at + i] = @truncate(u >> @intCast(8 * i));
    }

    // ── The rules on regions (PRM, "Register Region Restrictions") ──

    /// Whether the operation is done in floats, and its element size.
    fn execType(x: *Exec, k: usize) struct { float: bool, size: u32 } {
        var float = false;
        var size: u32 = 0;
        for (x.in.src[0..k]) |*o| {
            if (o.ty.isFloat()) float = true;
            var s: u32 = o.ty.bytes();
            if (o.ty == .uv or o.ty == .v) s = 2;
            if (s == 1) s = 2; // (bytes are computed on as words)
            size = @max(size, s);
        }
        return .{ .float = float, .size = size };
    }

    fn check(x: *Exec, k: usize, size: u32) Fail!void {
        const in = x.in;
        const n: u32 = x.channels();
        const d = &in.dst;
        if (d.file == .grf) {
            const ds: u32 = d.ty.bytes();
            if (d.region.hs == 0 or d.sub % ds != 0) return x.fail(.bad_region, d.nr, 10);
            const step = stride(d.region.hs) * ds;
            const raw_mov = in.op == .mov and in.src[0].ty == d.ty and !in.src[0].neg and !in.src[0].abs;
            if (n > 1) {
                // a narrower destination keeps the execution type's stride
                if (size > ds and step != size and !(raw_mov and ds == 1)) return x.fail(.bad_region, d.nr, 11);
                if (size > ds and d.sub % size != 0 and !raw_mov) return x.fail(.bad_region, d.nr, 12);
            }
            const last = d.sub + (n - 1) * step + ds - 1;
            if (last >= 64 or @as(u32, d.nr) * 32 + last >= 4096) return x.fail(.bad_region, d.nr, 13);
            // two registers written: evenly, from the first one's start
            if (last >= 32 and d.sub >= step) return x.fail(.bad_region, d.nr, 14);
        }
        for (in.src[0..k]) |*o| {
            if (o.file != .grf or o.indirect) continue;
            const a = try x.address(o, 0, n);
            const b = try x.address(o, n - 1, n);
            if ((b + o.ty.bytes() - 1) / 32 - a / 32 > 1) return x.fail(.bad_region, o.nr, 15);
            // a row does not cross a register
            const w: u32 = @as(u32, 1) << o.region.w;
            if (w > 1 and n > 1) {
                var c: u32 = 0;
                while (c < n) : (c += w) {
                    const p = try x.address(o, c, n);
                    const q = try x.address(o, c + w - 1, n);
                    if (p / 32 != (q + o.ty.bytes() - 1) / 32) return x.fail(.bad_region, o.nr, 16);
                }
            }
        }
        // 32 x 32-bit multiplies are Gen8's and Gen9's
        const g = x.g.gen;
        if ((in.op == .mul or in.op == .mad) and (g == .gen11 or g == .gen12)) {
            const p = &in.src[k - 2];
            const q = &in.src[k - 1];
            if (!p.ty.isFloat() and p.ty.bytes() >= 4 and q.ty.bytes() >= 4) return x.fail(.bad_region, q.nr, 17);
        }
        // the narrow factor stands second
        if (in.op == .mul and !in.src[0].ty.isFloat() and in.src[0].ty.bytes() < in.src[1].ty.bytes()) return x.fail(.bad_region, in.src[0].nr, 18);
        for (in.src[0..k]) |*o| if (o.ty == .df or d.ty == .df) return x.fail(.bad_instruction, 0, 0);
    }

    // ── Arithmetic ──

    fn alu(x: *Exec, mask: u32) Fail!void {
        const in = x.in;
        const n: u32 = x.channels();
        const k: usize = switch (eu.form(in.op)) {
            .one => 1,
            .two => if (in.op == .math and in.src[1].isNull()) 1 else 2,
            else => 3,
        };
        const e = x.execType(k);
        try x.check(k, e.size);
        // more than a register of the widest type: two halves, one after
        // the other
        var wide = e.size;
        if (!in.dst.isNull()) wide = @max(wide, in.dst.ty.bytes() * stride(in.dst.region.hs));
        const half: u32 = if (n > 1 and wide * n > 32) n / 2 else n;
        if (wide * half > 32 and n > 1) return x.fail(.bad_region, in.dst.nr, 20);
        var flags: u32 = 0;
        const flag_writes = in.cond != 0 and in.op != .math and in.op != .sel;
        var lo: u32 = 0;
        while (lo < n) : (lo += half) {
            var out: [32]Val = undefined;
            for (lo..lo + half) |c_| {
                const c: u32 = @intCast(c_);
                // (sel reads its predicate itself)
                const on = if (in.op == .sel and in.cond == 0) (x.here() >> @intCast(c)) & 1 != 0 else (mask >> @intCast(c)) & 1 != 0;
                if (!on) continue;
                var s: [3]Val = .{ .{}, .{}, .{} };
                for (0..k) |i| s[i] = try x.value(i, c, n, e.float);
                out[c] = try x.compute(&s, e.float, (mask >> @intCast(c)) & 1 != 0);
                if (flag_writes and x.flagOf(&s, out[c], e.float)) flags |= @as(u32, 1) << @intCast(c);
            }
            for (lo..lo + half) |c_| {
                const c: u32 = @intCast(c_);
                const on = if (in.op == .sel and in.cond == 0) (x.here() >> @intCast(c)) & 1 != 0 else (mask >> @intCast(c)) & 1 != 0;
                if (!on) continue;
                if (in.op == .cmp) {
                    // all ones where it holds
                    if (in.dst.isNull()) continue;
                    if (in.dst.ty.isFloat()) return x.fail(.bad_region, in.dst.nr, 21);
                    try x.store(c, .{ .i = if ((flags >> @intCast(c)) & 1 != 0) -1 else 0 }, false);
                } else try x.store(c, out[c], e.float);
            }
        }
        if (flag_writes) {
            const at = @as(u6, in.flag) * 16 + x.first();
            var f = (@as(u64, x.t.f[1]) << 32) | x.t.f[0];
            f = (f & ~(@as(u64, mask) << at)) | (@as(u64, flags) << at);
            x.t.f = .{ @truncate(f), @truncate(f >> 32) };
        }
    }

    fn flagOf(x: *const Exec, s: *const [3]Val, r: Val, float: bool) bool {
        const cond = x.in.cond;
        if (x.in.op == .cmp) return compare(cond, s[0], s[1], float);
        return compare(cond, r, .{}, float and x.in.dst.ty.isFloat());
    }

    fn compare(cond: u4, a: Val, b: Val, float: bool) bool {
        if (float) {
            const p: f32 = @bitCast(a.f);
            const q: f32 = @bitCast(b.f);
            return switch (cond) {
                eu.Cond.eq => p == q,
                eu.Cond.ne => p != q,
                eu.Cond.gt => p > q,
                eu.Cond.ge => p >= q,
                eu.Cond.lt => p < q,
                eu.Cond.le => p <= q,
                else => false,
            };
        }
        return switch (cond) {
            eu.Cond.eq => a.i == b.i,
            eu.Cond.ne => a.i != b.i,
            eu.Cond.gt => a.i > b.i,
            eu.Cond.ge => a.i >= b.i,
            eu.Cond.lt => a.i < b.i,
            eu.Cond.le => a.i <= b.i,
            else => false,
        };
    }

    fn compute(x: *Exec, s: *const [3]Val, float: bool, pred: bool) Fail!Val {
        const in = x.in;
        const bits: u6 = @intCast(@min(63, @as(u32, 8) * in.src[0].ty.bytes()));
        switch (in.op) {
            .mov => return s[0],
            .sel => {
                if (in.cond == 0) return if (pred) s[0] else s[1];
                if (in.cond != eu.Cond.lt and in.cond != eu.Cond.ge) return x.fail(.bad_instruction, 0, 0);
                if (float) {
                    // a signaling NaN gives a quiet one; a quiet one, the
                    // other operand
                    if (signaling(s[0].f)) return .{ .f = s[0].f | 0x40_0000 };
                    if (signaling(s[1].f)) return .{ .f = s[1].f | 0x40_0000 };
                    if (nan(s[1].f)) return s[0];
                    if (nan(s[0].f)) return s[1];
                }
                return if (compare(in.cond, s[0], s[1], float)) s[0] else s[1];
            },
            .cmp => return .{},
            .not => return .{ .i = ~s[0].i },
            .@"and" => return .{ .i = s[0].i & s[1].i },
            .@"or" => return .{ .i = s[0].i | s[1].i },
            .xor => return .{ .i = s[0].i ^ s[1].i },
            .shl, .shr, .asr => {
                if (float) return x.fail(.bad_instruction, 0, 0);
                // (the count's low 5 bits, 6 where quadwords take part)
                const wide = in.src[0].ty.bytes() == 8 or in.dst.ty.bytes() == 8;
                const n: u6 = @intCast(s[1].i & if (wide) @as(i64, 63) else 31);
                if (in.op == .shl) return .{ .i = s[0].i << n };
                if (in.op == .asr) return .{ .i = s[0].i >> n };
                const m: u64 = if (bits == 63) ~@as(u64, 0) else (@as(u64, 1) << bits) - 1;
                return .{ .i = @bitCast((@as(u64, @bitCast(s[0].i)) & m) >> n) };
            },
            .ror, .rol => {
                const v: u32 = @truncate(@as(u64, @bitCast(s[0].i)));
                const n: u32 = @intCast(s[1].i & 31);
                return .{ .i = if (in.op == .ror) std.math.rotr(u32, v, n) else std.math.rotl(u32, v, n) };
            },
            .add => {
                if (float) return .{ .f = try x.sum(s[0].f, s[1].f) };
                return .{ .i = s[0].i +% s[1].i };
            },
            .mul => {
                if (float) return .{ .f = try x.fma(s[0].f, s[1].f, null) ^ @intFromBool(x.g.options.wrong_floats) };
                return .{ .i = s[0].i *% s[1].i };
            },
            .mad => {
                // src0 + src1 * src2, rounded once (PRM: "FMA")
                if (float) return .{ .f = try x.fma(s[1].f, s[2].f, s[0].f) ^ @intFromBool(x.g.options.wrong_floats) };
                return .{ .i = s[0].i +% s[1].i *% s[2].i };
            },
            .dp4a => {
                var acc = s[0].i;
                const a: u32 = @truncate(@as(u64, @bitCast(s[1].i)));
                const b: u32 = @truncate(@as(u64, @bitCast(s[2].i)));
                for (0..4) |i| {
                    const p: u8 = @truncate(a >> @intCast(8 * i));
                    const q: u8 = @truncate(b >> @intCast(8 * i));
                    const pi: i64 = if (in.src[1].ty == .d) @as(i8, @bitCast(p)) else p;
                    const qi: i64 = if (in.src[2].ty == .d) @as(i8, @bitCast(q)) else q;
                    acc += pi * qi;
                }
                return .{ .i = acc };
            },
            .rndd, .rndu, .rndz, .rnde => {
                if (!float) return x.fail(.bad_instruction, 0, 0);
                const v: f32 = @bitCast(s[0].f);
                if (nan(s[0].f)) return .{ .f = s[0].f | 0x40_0000 };
                const r: f32 = switch (in.op) {
                    .rndd => @floor(v),
                    .rndu => @ceil(v),
                    .rndz => @trunc(v),
                    else => toEven(v),
                };
                // (the sign stays, zeros included)
                return .{ .f = (@as(u32, @bitCast(r)) & 0x7fff_ffff) | (s[0].f & 0x8000_0000) };
            },
            .cbit => return .{ .i = @popCount(@as(u32, @truncate(@as(u64, @bitCast(s[0].i))))) },
            .bfrev => return .{ .i = @bitReverse(@as(u32, @truncate(@as(u64, @bitCast(s[0].i))))) },
            .math => return .{ .f = try x.math(s[0].f) },
            else => return x.fail(.bad_instruction, 0, 0),
        }
    }

    fn sum(x: *Exec, a: u32, b: u32) Fail!u32 {
        return x.fma(a, 0x3f80_0000, b);
    }

    /// a * b + c with one rounding (c null: the product alone).
    fn fma(x: *Exec, a: u32, b: u32, c: ?u32) Fail!u32 {
        if (x.rounding() != .rne) return x.fail(.bad_instruction, 0, 1);
        const p = @as(f64, @as(f32, @bitCast(a))) * @as(f64, @as(f32, @bitCast(b)));
        var r: f32 = undefined;
        if (c) |cc| {
            const q: f64 = @as(f32, @bitCast(cc));
            const s = p + q;
            if (std.math.isFinite(s) and p != 0 and q != 0) {
                // what the sum lost makes its last bit odd: then the
                // second rounding is the only one that counts
                const z = s - p;
                const lost = (p - (s - z)) + (q - z);
                var u: u64 = @bitCast(s);
                if (lost != 0 and u & 1 == 0) {
                    if ((lost > 0) == (s > 0)) u += 1 else u -= 1;
                }
                r = @floatCast(@as(f64, @bitCast(u)));
            } else r = @floatCast(s);
        } else r = @floatCast(p);
        if (r != r) return 0x7fc0_0000;
        return x.flush(@bitCast(r));
    }

    fn math(x: *Exec, a: u32) Fail!u32 {
        const v: f64 = @as(f32, @bitCast(a));
        if (nan(a)) return a | 0x40_0000;
        // each function's largest error (PRM, "Extended Math Function")
        var ulps: i64 = 0;
        var off: f64 = 0;
        const r: f64 = switch (x.in.cond) {
            eu.Math.inv => blk: {
                ulps = 1;
                break :blk if (v == 0) (if (a >> 31 != 0) -std.math.inf(f64) else std.math.inf(f64)) else 1.0 / v;
            },
            eu.Math.log => blk: {
                if (v == 0) break :blk -std.math.inf(f64);
                if (v < 0) break :blk std.math.nan(f64);
                const l = std.math.log2(v);
                off = if (v >= 0.5 and v <= 2) 0x1p-21 else @abs(l) * 0x1p-21;
                break :blk l;
            },
            eu.Math.exp => blk: {
                ulps = 3;
                break :blk std.math.exp2(v);
            },
            eu.Math.sqt => blk: {
                ulps = 1;
                if (v == 0) return a;
                break :blk if (v < 0) std.math.nan(f64) else @sqrt(v);
            },
            eu.Math.rsqt => blk: {
                ulps = 3;
                if (v == 0) break :blk (if (a >> 31 != 0) -std.math.inf(f64) else std.math.inf(f64));
                break :blk if (v < 0) std.math.nan(f64) else 1.0 / @sqrt(v);
            },
            eu.Math.sin, eu.Math.cos => blk: {
                off = 0.0008;
                break :blk if (x.in.cond == eu.Math.sin) @sin(v) else @cos(v);
            },
            else => return x.fail(.bad_instruction, x.in.cond, 0),
        };
        var out: f32 = @floatCast(r);
        if (out != out) return 0x7fc0_0000;
        if (!x.g.options.exact_math and std.math.isFinite(out) and @abs(out) >= 0x1p-120 and @abs(out) < 0x1p120) {
            // a fixed error for each input, up to the largest
            const h = (a *% 0x9e37_79b9) >> 8;
            if (ulps != 0) {
                const e = @as(i64, h % @as(u32, @intCast(2 * ulps + 1))) - ulps;
                out = @bitCast(@as(u32, @intCast(@as(i64, @as(u32, @bitCast(out))) + e)));
            } else {
                const e = (@as(f64, @floatFromInt(h % 2001)) - 1000.0) / 1000.0 * off * 0.96;
                out = @floatCast(r + e);
            }
        }
        return x.flush(@bitCast(out));
    }

    // ── Messages ──

    fn send(x: *Exec, mask: u32) Fail!void {
        const in = x.in;
        const t = x.t;
        const m = Message.of(in);
        x.g.stats.sends += 1;
        if (in.eot) {
            // the end: the spawner told, from the last 16 registers
            if (in.sfid != eu.Sfid.spawner or in.src[0].nr < 112) return x.fail(.bad_message, in.sfid, m.desc);
            for (t.pc) |p| if (p != t.ip and p != NEVER) return x.fail(.lost_channels, 0, p);
            t.state = .done;
            return;
        }
        const payload = @as(u32, in.src[0].nr) + m.mlen;
        if (in.src[0].file != .grf or payload > 128 or m.mlen == 0) return x.fail(.bad_message, in.sfid, m.desc);
        if (m.ex_mlen != 0 and (in.src[1].file != .grf or @as(u32, in.src[1].nr) + m.ex_mlen > 128)) return x.fail(.bad_message, in.sfid, m.desc);
        if (m.rlen != 0 and @as(u32, in.dst.nr) + m.rlen > 128) return x.fail(.bad_message, in.sfid, m.desc);
        switch (in.sfid) {
            eu.Sfid.gateway => {
                // the barrier: a header whose dword 2 keeps only r0.2's
                // barrier number
                if (m.desc & 7 != 4 or m.mlen != 1 or m.rlen != 0) return x.fail(.bad_message, in.sfid, m.desc);
                const h = std.mem.bytesAsSlice(u32, std.mem.sliceAsBytes(t.r[in.src[0].nr..][0..1]));
                const id: u32 = switch (x.g.gen) {
                    .gen8 => 0x0f00_0000,
                    .gen9 => 0x8f00_0000,
                    else => 0x7f00_0000,
                };
                if (h[2] & ~id != 0) return x.fail(.bad_message, in.sfid, h[2]);
                t.signalled = true;
            },
            eu.Sfid.dc0, eu.Sfid.dc1 => try x.dataPort(mask, m),
            else => return x.fail(.bad_message, in.sfid, m.desc),
        }
    }

    /// The payload's register `i`: the first part, then the second.
    fn payloadReg(x: *Exec, m: Message, i: u32) *[32]u8 {
        const in = x.in;
        if (i < m.mlen) return &x.t.r[in.src[0].nr + i];
        return &x.t.r[in.src[1].nr + i - m.mlen];
    }
    fn slot(x: *Exec, m: Message, first_reg: u32, c: u32) *align(1) u32 {
        return @ptrCast(x.payloadReg(m, first_reg + c / 8)[(c % 8) * 4 ..][0..4]);
    }

    fn dataPort(x: *Exec, mask: u32, m: Message) Fail!void {
        const in = x.in;
        const t = x.t;
        const dc1 = in.sfid == eu.Sfid.dc1;
        const kind = (m.desc >> 14) & 0x1f;
        const ctl = (m.desc >> 8) & 0x3f;
        const bti: u32 = m.desc & 0xff;
        // memory fence: it answers when all before it is done
        if (!dc1 and kind == 7) {
            if (m.mlen != 1 or m.rlen > 1 or !m.header) return x.fail(.bad_message, in.sfid, m.desc);
            if (m.rlen == 1) @memset(&t.r[in.dst.nr], 0xee);
            return;
        }
        if (m.header) return x.fail(.bad_message, in.sfid, m.desc);
        const mem: []u8 = if (bti == BTI_SLM) x.g.slm else if (bti < x.g.surfaces.len) x.g.surfaces[bti] else return x.fail(.bad_message, bti, m.desc);
        var wide: bool = undefined;
        var elements: u32 = 1;
        var size: u32 = 4;
        const Do = enum { read, write, atomic };
        var do: Do = undefined;
        if (dc1) switch (kind) {
            1, 9 => { // untyped surface read, write
                wide = switch (ctl >> 4) {
                    1 => true,
                    2 => false,
                    else => return x.fail(.bad_message, in.sfid, m.desc),
                };
                // channels: a set bit leaves one out
                elements = switch (ctl & 0xf) {
                    0xe => 1,
                    0xc => 2,
                    0x8 => 3,
                    0 => 4,
                    else => return x.fail(.bad_message, in.sfid, m.desc),
                };
                do = if (kind == 1) .read else .write;
            },
            2 => { // untyped atomic
                wide = ctl & 0x10 == 0;
                do = .atomic;
            },
            else => return x.fail(.bad_message, in.sfid, m.desc),
        } else switch (kind) {
            4, 12 => { // byte scattered read, write
                wide = ctl & 1 != 0;
                size = switch ((ctl >> 2) & 3) {
                    0 => 1,
                    1 => 2,
                    2 => 4,
                    else => return x.fail(.bad_message, in.sfid, m.desc),
                };
                do = if (kind == 4) .read else .write;
            },
            else => return x.fail(.bad_message, in.sfid, m.desc),
        }
        const n: u32 = if (wide) 16 else 8;
        if (n != x.channels() or (wide and in.group != 0)) return x.fail(.bad_message, in.sfid, m.desc);
        const regs = n / 8;
        const op: u4 = @truncate(ctl);
        const operands: u32 = if (do != .atomic) elements else switch (op) {
            14 => 2,
            5, 6 => 0,
            else => 1,
        };
        const want_len = regs + if (do == .read) 0 else operands * regs;
        const answer = if (do == .read) elements * regs else if (do == .atomic and ctl & 0x20 != 0) regs else 0;
        if (m.mlen + m.ex_mlen != want_len or m.rlen != answer) return x.fail(.bad_message, m.mlen + m.ex_mlen, m.desc);
        // (the answer lands after every address was read)
        var got: [16][4]u32 = undefined;
        for (0..n) |c_| {
            const c: u32 = @intCast(c_);
            if ((mask >> @intCast(c)) & 1 == 0) continue;
            const at: u64 = x.slot(m, 0, c).*;
            if (at % size != 0) return x.fail(.misaligned, bti, at);
            if (at + elements * size > mem.len) return x.fail(.out_of_bounds, bti, at);
            const p = mem[@intCast(at)..];
            switch (do) {
                .read => for (0..elements) |e| {
                    const v: u32 = @truncate(load(p[e * size ..], size));
                    // (above a byte or word the answer is not defined)
                    got[c][e] = if (size == 4) v else v | (@as(u32, 0xa5a5_a5a5) << @intCast(8 * size));
                },
                .write => for (0..elements) |e| {
                    const v = x.slot(m, regs * @as(u32, @intCast(1 + e)), c).*;
                    for (0..size) |b| p[e * size + b] = @truncate(v >> @intCast(8 * b));
                },
                .atomic => {
                    const w: *align(1) u32 = @ptrCast(p[0..4]);
                    const old = w.*;
                    const v = if (operands > 0) x.slot(m, regs, c).* else 0;
                    const si: i32 = @bitCast(v);
                    const so: i32 = @bitCast(old);
                    w.* = switch (op) {
                        1 => old & v,
                        2 => old | v,
                        3 => old ^ v,
                        4 => v,
                        5 => old +% 1,
                        6 => old -% 1,
                        7 => old +% v,
                        8 => old -% v,
                        9 => v -% old,
                        10 => @bitCast(@max(so, si)),
                        11 => @bitCast(@min(so, si)),
                        12 => @max(old, v),
                        13 => @min(old, v),
                        // compare with the first operand, store the second
                        14 => if (old == v) x.slot(m, 2 * regs, c).* else old,
                        else => return x.fail(.bad_message, op, m.desc),
                    };
                    got[c][0] = old;
                },
            }
        }
        if (answer == 0) return;
        for (0..n) |c_| {
            const c: u32 = @intCast(c_);
            if ((mask >> @intCast(c)) & 1 == 0) continue;
            for (0..elements) |e| {
                const r = in.dst.nr + @as(u32, @intCast(e)) * regs + c / 8;
                std.mem.writeInt(u32, t.r[r][(c % 8) * 4 ..][0..4], got[c][e], .little);
            }
        }
    }
};

/// The parts of a message descriptor every shared function has.
const Message = struct {
    desc: u32,
    mlen: u32,
    ex_mlen: u32,
    rlen: u32,
    header: bool,

    fn of(in: *const Inst) Message {
        return .{
            .desc = in.desc,
            .mlen = (in.desc >> 25) & 0xf,
            .ex_mlen = (in.ex_desc >> 6) & 0xf,
            .rlen = (in.desc >> 20) & 0x1f,
            .header = (in.desc >> 19) & 1 != 0,
        };
    }
};

// ── Numbers ─────────────────────────────────────────────────────────────────

fn nan(b: u32) bool {
    return b & 0x7fff_ffff > 0x7f80_0000;
}
fn signaling(b: u32) bool {
    return nan(b) and b & 0x40_0000 == 0;
}

fn toEven(v: f32) f32 {
    if (!(@abs(v) < 0x1p23)) return v;
    const f = @floor(v);
    const d = v - f;
    if (d < 0.5) return f;
    if (d > 0.5) return f + 1;
    return if (@mod(f, 2.0) == 0) f else f + 1;
}

fn limits(t: Type) [2]i64 {
    return switch (t) {
        .ub => .{ 0, 0xff },
        .uw => .{ 0, 0xffff },
        .ud => .{ 0, 0xffff_ffff },
        .b => .{ -0x80, 0x7f },
        .w => .{ -0x8000, 0x7fff },
        .d => .{ -0x8000_0000, 0x7fff_ffff },
        else => .{ std.math.minInt(i64), std.math.maxInt(i64) },
    };
}

/// Toward zero, clamped to the type, a NaN 0 (PRM, "Float to Integer").
fn singleToInt(b: u32, t: Type) i64 {
    if (nan(b)) return 0;
    const v: f64 = @as(f32, @bitCast(b));
    const l = limits(t);
    if (v <= @as(f64, @floatFromInt(l[0]))) return l[0];
    if (v >= @as(f64, @floatFromInt(l[1]))) return l[1];
    return @intFromFloat(@trunc(v));
}

/// |x| = n * 2^e, more than `keep` bits rounded away.
fn roundTo(n: u64, neg: bool, drop: u6, mode: Exec.Rounding) u64 {
    if (drop == 0) return n;
    const q = n >> drop;
    const rest = n & ((@as(u64, 1) << drop) - 1);
    if (rest == 0) return q;
    const half = @as(u64, 1) << (drop - 1);
    const up = switch (mode) {
        .rne => rest > half or (rest == half and q & 1 == 1),
        .ru => !neg,
        .rd => neg,
        .rz => false,
    };
    return q + @intFromBool(up);
}

fn intToSingle(i: i64, mode: Exec.Rounding) u32 {
    if (i == 0) return 0;
    const neg = i < 0;
    const n: u64 = @abs(i);
    const top: u6 = @intCast(63 - @clz(n));
    var e: u32 = @as(u32, top) + 127;
    var m: u64 = undefined;
    if (top > 23) {
        m = roundTo(n, neg, top - 23, mode);
        if (m == 1 << 24) {
            m >>= 1;
            e += 1;
        }
    } else m = n << (23 - top);
    return (@as(u32, @intFromBool(neg)) << 31) | (e << 23) | @as(u32, @intCast(m & 0x7f_ffff));
}

fn halfToSingle(h: u16, flush_denorm: bool) u32 {
    const sign = @as(u32, h & 0x8000) << 16;
    const e: u32 = (h >> 10) & 0x1f;
    var m: u32 = h & 0x3ff;
    if (e == 31) return sign | 0x7f80_0000 | (m << 13) | (if (m != 0) @as(u32, 0x40_0000) else 0);
    if (e != 0) return sign | ((e + 112) << 23) | (m << 13);
    if (m == 0 or flush_denorm) return sign;
    // the leading bit found
    var ex: u32 = 113;
    while (m & 0x400 == 0) {
        m <<= 1;
        ex -= 1;
    }
    return sign | (ex << 23) | ((m & 0x3ff) << 13);
}

fn singleToHalf(b: u32, mode: Exec.Rounding) u32 {
    const sign = (b >> 16) & 0x8000;
    const neg = sign != 0;
    if (nan(b)) return sign | 0x7e00 | ((b >> 13) & 0x3ff);
    const e: i32 = @intCast((b >> 23) & 0xff);
    if (e == 255) return sign | 0x7c00;
    const m: u64 = (b & 0x7f_ffff) | (if (e != 0) @as(u32, 0x80_0000) else 0);
    if (m == 0) return sign;
    // the value is m * 2^(max(e,1) - 150); a half's last place is 2^-24
    // for its denormals, 2^(eh - 25) else
    const he = @as(i32, @max(e, 1)) - 112;
    const drop: i32 = if (he >= 1) 13 else @min(13 + 1 - he, 40);
    const q: u32 = @intCast(roundTo(m, neg, @intCast(drop), mode));
    // (a carry out of the fraction steps the exponent by itself)
    const h: u32 = if (he >= 1) (@as(u32, @intCast(he - 1)) << 10) + q else q;
    if (h >= 0x7c00) {
        const inf = switch (mode) {
            .rne => true,
            .ru => !neg,
            .rd => neg,
            .rz => false,
        };
        return sign | if (inf) @as(u32, 0x7c00) else 0x7bff;
    }
    return sign | h;
}

/// The kernel's bytes as instructions, into `out`.
pub fn decodeAll(gen: Gen, code: []const u8, out: []Inst) eu.Error![]const Inst {
    const n = code.len / 16;
    if (n > out.len or code.len % 16 != 0) return error.BadField;
    for (0..n) |i| {
        var w: [4]u32 = undefined;
        for (&w, 0..) |*x, k| x.* = std.mem.readInt(u32, code[i * 16 + k * 4 ..][0..4], .little);
        out[i] = try eu.decode(gen, w);
    }
    return out[0..n];
}

// ── Tests ───────────────────────────────────────────────────────────────────

test "eu emulator: conversions between halves, singles and integers" {
    const t = std.testing;
    // (IEEE 754 binary16's landmarks)
    try t.expectEqual(@as(u32, 0x3f80_0000), halfToSingle(0x3c00, false));
    try t.expectEqual(@as(u32, 0x3380_0000), halfToSingle(0x0001, false)); // 2^-24
    try t.expectEqual(@as(u32, 0), halfToSingle(0x0001, true));
    try t.expectEqual(@as(u32, 0x477f_e000), halfToSingle(0x7bff, false)); // 65504
    try t.expectEqual(@as(u32, 0x7bff), singleToHalf(0x477f_e000, .rne));
    try t.expectEqual(@as(u32, 0x7c00), singleToHalf(0x477f_f000, .rne)); // 65520: to infinity
    try t.expectEqual(@as(u32, 0x7bff), singleToHalf(0x477f_f000, .rz));
    try t.expectEqual(@as(u32, 0), singleToHalf(0x3300_0000, .rne)); // 2^-25: a tie, to even
    try t.expectEqual(@as(u32, 1), singleToHalf(0x3300_0001, .rne));
    try t.expectEqual(@as(u32, 1), singleToHalf(0x0000_0001, .ru));
    try t.expectEqual(@as(u32, 0x0400), singleToHalf(0x387f_ffff, .rne)); // rounds up to the least normal
    // every half through a single and back
    for (0..0x10000) |h| {
        if (h & 0x7c00 == 0x7c00 and h & 0x3ff != 0) continue;
        for ([_]Exec.Rounding{ .rne, .rz, .ru, .rd }) |m| try t.expectEqual(@as(u32, @intCast(h)), singleToHalf(halfToSingle(@intCast(h), false), m));
    }
    try t.expectEqual(@as(u32, 0x4b80_0000), intToSingle(16777217, .rne));
    try t.expectEqual(@as(u32, 0x4b80_0001), intToSingle(16777217, .ru));
    try t.expectEqual(@as(u32, 0xcf00_0000), intToSingle(-2147483648, .rne));
    try t.expectEqual(@as(i64, 0xffff_ffff), singleToInt(0x4f80_0000, .ud)); // 2^32 (the PRM's table)
    try t.expectEqual(@as(i64, -0x8000_0000), singleToInt(0xcf80_0000, .d));
    try t.expectEqual(@as(i64, 0), singleToInt(0xffff_ffff, .d));
}
