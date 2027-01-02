//! What a page makes heard: a graph of nodes as WebAudio has it, players of
//! sound files, streams from a microphone, recordings. It opens nothing. The
//! scripts build the graph on their thread; `mix`, `feed` and `need` belong to
//! another one, so that a long script leaves no gap. Everything else wants
//! the lock held. Blocks of 128 frames, two channels.
const std = @import("std");
const builtin = @import("builtin");
const js = @import("js");
const wav_read = @import("wav_read");
const mp3 = @import("mp3.sig");
const Region = js.heap.Region;

pub const rate = 48000;
pub const block = 128;
const V = @Vector(block, f32);
const Ear = [2][block]f32;
const nothing: Ear = @splat(@splat(0));
pub const no = 0xFFFF;
const inf = std.math.inf(f64);
const max_nodes = 2048;
const max_edges = 8192;
const max_events = 16384;
const max_waves = 512;
/// Memory of all sounds that are kept.
const max_bytes = 256 << 20;
/// An edge that leads to a parameter has this and its number.
pub const to_param = 100;
/// An edge with all channels.
pub const both = 255;

pub const Kind = enum(u8) { free, out, gain, tone, buffer, constant, delay, filter, pan, squeeze, shaper, echo, meter, split, join, stream, tap, player };

pub const Lock = if (builtin.os.tag == .windows) struct {
    p: ?*anyopaque = null,
    extern "kernel32" fn AcquireSRWLockExclusive(*?*anyopaque) callconv(.winapi) void;
    extern "kernel32" fn ReleaseSRWLockExclusive(*?*anyopaque) callconv(.winapi) void;
    pub fn take(l: *@This()) void {
        AcquireSRWLockExclusive(&l.p);
    }
    pub fn give(l: *@This()) void {
        ReleaseSRWLockExclusive(&l.p);
    }
} else if (builtin.os.tag == .macos) struct {
    p: std.c.os_unfair_lock = .{},
    pub fn take(l: *@This()) void {
        std.c.os_unfair_lock_lock(&l.p);
    }
    pub fn give(l: *@This()) void {
        std.c.os_unfair_lock_unlock(&l.p);
    }
} else struct {
    held: std.atomic.Value(bool) = .init(false),
    pub fn take(l: *@This()) void {
        while (l.held.swap(true, .acquire)) std.atomic.spinLoopHint();
    }
    pub fn give(l: *@This()) void {
        l.held.store(false, .release);
    }
};

/// A value that may follow a plan. `tc` above 0: it moves towards `goal`.
const Param = struct { v: f64 = 0, at: f64 = 0, goal: f64 = 0, tc: f64 = 0, first: u16 = no, in: u16 = no };
pub const Step = enum(u8) { set, line, curve, target };
const Event = struct { kind: Step, t: f64, v: f64, c: f64, next: u16 };
const Edge = struct { from: u16, ch: u8, port: u8, next: u16 };

pub const Node = struct {
    kind: Kind = .free,
    ctx: u8 = 0,
    /// Which kind of tone or filter.
    form: u8 = 0,
    /// No script holds it.
    loose: bool = false,
    loop: bool = false,
    mono: bool = true,
    silent: bool = true,
    /// Heard something of two channels.
    wide: bool = false,
    /// A delay whose input comes after all others.
    owes: bool = false,
    told: bool = false,
    state: enum(u8) { idle, on, done } = .idle,
    serial: u32 = 0,
    in: u16 = no,
    /// Its sound; the slot of its stream; what a delay holds.
    wave: u32 = 0,
    size: u32 = 0,
    stamp: u64 = 0,
    /// Seconds that it was silent, and that it may sound after its input.
    quiet: f64 = 0,
    tail: f64 = 0,
    p: [5]Param = @splat(.{}),
    t0: f64 = 0,
    t1: f64 = inf,
    left: f64 = inf,
    at: f64 = 0,
    loop0: f64 = 0,
    loop1: f64 = 0,
    z: [2][2]f64 = @splat(@splat(0)),
    level: f32 = 0,
    mem: Region = .{},
    out: Ear = nothing,

    fn floats(n: *const Node) []f32 {
        const p: [*]f32 = @ptrCast(@alignCast(n.mem.base));
        return p[0 .. n.mem.committed / 4];
    }
    pub fn track(n: *const Node) *Track {
        return @ptrCast(@alignCast(n.mem.base));
    }
};
/// Samples that nodes play: channel after channel.
const Wave = struct { serial: u32 = 0, mem: Region = .{}, ch: u8 = 0, n: u32 = 0, rate: f64 = rate, used: u64 = 0 };
pub const Ctx = struct { state: enum(u8) { free, still, runs, closed } = .free, live: bool = false, rate: f64 = rate, frames: u64 = 0, out: u16 = 0 };
/// Samples that come from a microphone or a node.
const Stream = struct {
    on: bool = false,
    /// Of the wire; 0: from a node.
    id: u32 = 0,
    mute: bool = false,
    ch: u8 = 1,
    w: u64 = 0,
    mem: Region = .{},
    const room = 1 << 16;
    fn ring(s: *const Stream, c: usize) *[room]f32 {
        const p: [*]f32 = @ptrCast(@alignCast(s.mem.base));
        return p[c * room ..][0..room];
    }
};
/// A recording: 16 bit samples of a stream that no script has taken yet.
const Tape = struct { on: bool = false, still: bool = false, full: bool = false, stream: u8 = 0, n: usize = 0, mem: Region = .{} };

pub const Mixer = struct {
    region: Region,
    lock: Lock,
    /// Null: the app has not said yet.
    heard: ?bool,
    /// Something ended that scripts were not told of.
    news: std.atomic.Value(bool),
    /// Microseconds from mixing to hearing, as the app says.
    late: std.atomic.Value(u32),
    tick: u64,
    deep: u32,
    rounds: u64,
    top: u16,
    edge_free: u16,
    event_free: u16,
    bytes: usize,
    rest: usize,
    last: Ear,
    /// Those of pages inside of this page: heard through this one, and locked
    /// only after it.
    guests: [12]?*Mixer,
    nodes: [max_nodes]Node,
    edges: [max_edges]Edge,
    events: [max_events]Event,
    waves: [max_waves]Wave,
    ctxs: [16]Ctx,
    streams: [16]Stream,
    tapes: [8]Tape,
    /// Only for the scripts' side: when the collector last saw a node.
    seen: [max_nodes]u32,
    round: u32,
    cos: [1 << 14]f32,
    sin: [1 << 14]f32,
    sinc: [33][16]f32,
    /// Only for the scripts' side.
    re: [1 << 15]f32,
    im: [1 << 15]f32,

    pub fn create() error{OutOfMemory}!*Mixer {
        var r = try Region.reserve(std.mem.alignForward(usize, @sizeOf(Mixer), 1 << 16));
        errdefer r.release();
        try r.need(@sizeOf(Mixer));
        const m: *Mixer = @ptrCast(@alignCast(r.base));
        m.region = r;
        m.lock = .{};
        m.tick = 0;
        m.bytes = 0;
        for (&m.nodes) |*n| n.* = .{};
        for (&m.waves) |*w| w.* = .{};
        for (&m.streams) |*s| s.* = .{};
        for (&m.tapes) |*t| t.* = .{};
        for (&m.cos, &m.sin, 0..) |*c, *s, i| {
            const a = std.math.pi * @as(f64, @floatFromInt(i)) / (1 << 14);
            c.* = @floatCast(@cos(a));
            s.* = @floatCast(@sin(a));
        }
        for (&m.sinc, 0..) |*l, k| {
            var total: f64 = 0;
            for (l, 0..) |*w, i| {
                const x = @as(f64, @floatFromInt(i)) - 7 - @as(f64, @floatFromInt(k)) / 32;
                const y = std.math.pi * x * 0.95;
                const bend = 0.42 + 0.5 * @cos(std.math.pi * x / 8) + 0.08 * @cos(std.math.pi * x / 4);
                const z = (if (@abs(y) < 1e-9) 1 else @sin(y) / y) * bend;
                w.* = @floatCast(z);
                total += z;
            }
            for (l) |*w| w.* = @floatCast(w.* / total);
        }
        m.reset();
        return m;
    }
    pub fn destroy(m: *Mixer) void {
        m.lock.take();
        m.empty();
        m.lock.give();
        var r = m.region;
        r.release();
    }
    /// Another page: all of it is gone.
    pub fn clear(m: *Mixer) void {
        m.lock.take();
        defer m.lock.give();
        m.empty();
        m.reset();
    }
    fn empty(m: *Mixer) void {
        for (&m.nodes) |*n| if (n.kind != .free) n.mem.release();
        for (&m.waves) |*w| w.mem.release();
        for (&m.streams) |*s| s.mem.release();
        for (&m.tapes) |*t| t.mem.release();
    }
    fn reset(m: *Mixer) void {
        m.heard = null;
        m.news = .init(false);
        m.late = .init(0);
        m.deep = 0;
        m.rounds = 0;
        m.top = 0;
        m.bytes = 0;
        m.rest = block;
        m.last = nothing;
        m.guests = @splat(null);
        m.round = 1;
        for (&m.nodes) |*n| n.* = .{ .serial = n.serial };
        for (&m.waves) |*w| w.* = .{ .serial = w.serial };
        for (&m.streams) |*s| s.* = .{};
        for (&m.tapes) |*t| t.* = .{};
        for (&m.ctxs) |*c| c.* = .{};
        for (&m.edges, 1..) |*e, i| e.next = if (i < max_edges) @intCast(i) else no;
        for (&m.events, 1..) |*e, i| e.next = if (i < max_events) @intCast(i) else no;
        m.edge_free = 0;
        m.event_free = 0;
        @memset(&m.seen, 0);
        // The first context is that of <audio>.
        m.ctxs[m.context(rate, true).?].state = .runs;
    }

    // ── What scripts build ──────────────────────────────────────────────────

    pub fn context(m: *Mixer, hz: f64, live: bool) ?u8 {
        for (&m.ctxs, 0..) |*c, i| if (c.state == .free or (c.state == .closed and m.isBare(@intCast(i)))) {
            if (c.state == .closed) m.drop(c.out);
            c.* = .{ .state = .still, .live = live, .rate = hz };
            c.out = m.node(.out, @intCast(i)) orelse {
                c.state = .free;
                return null;
            };
            return @intCast(i);
        };
        return null;
    }
    fn isBare(m: *const Mixer, c: u8) bool {
        for (m.nodes[0..m.top], 0..) |*n, i| if (n.kind != .free and n.ctx == c and i != m.ctxs[c].out) return false;
        return true;
    }
    /// It never sounds again; its nodes go when scripts let go of them.
    pub fn close(m: *Mixer, c: u8) void {
        for (m.nodes[0..m.top], 0..) |*n, i| if (n.kind != .free and n.ctx == c and i != m.ctxs[c].out) {
            for (&n.p) |*p| m.cutAll(&p.in, null);
            m.cutAll(&n.in, null);
            n.state = .done;
        };
        m.ctxs[c].state = .closed;
    }
    pub fn node(m: *Mixer, kind: Kind, ctx: u8) ?u16 {
        for (&m.nodes, 0..) |*n, i| if (n.kind == .free) {
            n.* = .{ .kind = kind, .ctx = ctx, .serial = n.serial +% 1 };
            m.seen[i] = m.round;
            m.top = @max(m.top, @as(u16, @intCast(i + 1)));
            return @intCast(i);
        };
        return null;
    }
    /// The nodes that the collector did not see belong to nobody.
    pub fn sweep(m: *Mixer) void {
        for (m.nodes[0..m.top], 0..) |*n, i| {
            if (n.kind != .free and m.seen[i] != m.round and !m.isOut(@intCast(i))) n.loose = true;
        }
        m.reap();
    }
    fn isOut(m: *const Mixer, i: u16) bool {
        return m.nodes[i].kind == .out;
    }
    /// Frees what nobody holds and what cannot be heard any more.
    fn reap(m: *Mixer) void {
        var alive: [max_nodes]bool = @splat(false);
        var any = false;
        for (m.nodes[0..m.top], 0..) |*n, i| {
            if (n.kind == .free) continue;
            alive[i] = !n.loose or n.state == .on or !n.silent or n.quiet < n.tail;
            if (!alive[i]) any = true;
        }
        if (!any) return;
        var more = true;
        while (more) {
            more = false;
            for (m.nodes[0..m.top], 0..) |*n, i| {
                if (alive[i] or n.kind == .free) continue;
                if (m.fed(n.in, &alive) or for (&n.p) |*p| {
                    if (m.fed(p.in, &alive)) break true;
                } else false) {
                    alive[i] = true;
                    more = true;
                }
            }
        }
        for (m.nodes[0..m.top], 0..) |*n, i| if (n.kind != .free and !alive[i]) m.drop(@intCast(i));
        while (m.top > 0 and m.nodes[m.top - 1].kind == .free) m.top -= 1;
    }
    fn fed(m: *const Mixer, first: u16, alive: *const [max_nodes]bool) bool {
        var e = first;
        while (e != no) : (e = m.edges[e].next) if (alive[m.edges[e].from]) return true;
        return false;
    }
    fn drop(m: *Mixer, i: u16) void {
        const n = &m.nodes[i];
        m.unwire(i, null, null, null);
        m.cutAll(&n.in, null);
        for (&n.p) |*p| {
            m.cutAll(&p.in, null);
            m.forget(p, -inf);
        }
        if (n.kind == .tap) m.closeStream(@intCast(n.wave));
        n.mem.release();
        n.* = .{ .serial = n.serial };
    }

    pub fn wire(m: *Mixer, from: u16, ch: u8, to: u16, port: u8) bool {
        const n = &m.nodes[to];
        const list = if (port >= to_param) &n.p[port - to_param].in else &n.in;
        var e = list.*;
        while (e != no) : (e = m.edges[e].next) {
            const q = &m.edges[e];
            if (q.from == from and q.ch == ch and q.port == port) return true;
        }
        const i = m.edge_free;
        if (i == no) return false;
        m.edge_free = m.edges[i].next;
        m.edges[i] = .{ .from = from, .ch = ch, .port = port, .next = list.* };
        list.* = i;
        return true;
    }
    const Which = struct { from: u16, ch: ?u8, port: ?u8 };
    /// Null: all of them.
    fn cutAll(m: *Mixer, list: *u16, w: ?Which) void {
        var at = list;
        while (at.* != no) {
            const i = at.*;
            const q = &m.edges[i];
            if (w) |x| if (q.from != x.from or (x.ch orelse q.ch) != q.ch or (x.port orelse q.port) != q.port) {
                at = &q.next;
                continue;
            };
            at.* = q.next;
            q.next = m.edge_free;
            m.edge_free = i;
        }
    }
    pub fn unwire(m: *Mixer, from: u16, ch: ?u8, to: ?u16, port: ?u8) void {
        const w = Which{ .from = from, .ch = ch, .port = port };
        for (m.nodes[0..m.top], 0..) |*n, i| {
            if (n.kind == .free or i != (to orelse i)) continue;
            m.cutAll(&n.in, w);
            for (&n.p) |*p| m.cutAll(&p.in, w);
        }
    }

    // Plans of parameters

    pub fn now(m: *const Mixer, n: *const Node) f64 {
        const c = &m.ctxs[n.ctx];
        return @as(f64, @floatFromInt(c.frames)) / c.rate;
    }
    pub fn plan(m: *Mixer, n: *Node, k: usize, how: Step, v: f64, t: f64, c: f64) bool {
        const p = &n.p[k];
        const i = m.event_free;
        if (i == no) return false;
        // A ramp with nothing before it begins now.
        if (p.first == no and (how == .line or how == .curve)) {
            const at = m.now(n);
            p.* = .{ .v = m.follow(p, at), .at = at, .in = p.in };
        }
        m.event_free = m.events[i].next;
        var at = &p.first;
        while (at.* != no and m.events[at.*].t <= t) at = &m.events[at.*].next;
        m.events[i] = .{ .kind = how, .t = t, .v = v, .c = c, .next = at.* };
        at.* = i;
        return true;
    }
    pub fn put(m: *Mixer, n: *Node, k: usize, v: f64) void {
        const p = &n.p[k];
        p.v = v;
        p.at = m.now(n);
        p.tc = 0;
    }
    pub fn value(m: *Mixer, n: *Node, k: usize) f64 {
        return m.follow(&n.p[k], m.now(n));
    }
    /// Its plans from `t` on are gone.
    pub fn forget(m: *Mixer, p: *Param, t: f64) void {
        var at = &p.first;
        while (at.* != no) {
            const i = at.*;
            const e = &m.events[i];
            if (e.t < t) {
                at = &e.next;
                continue;
            }
            at.* = e.next;
            e.next = m.event_free;
            m.event_free = i;
        }
    }
    /// As it would be at `t`, and it stays there.
    pub fn hold(m: *Mixer, n: *Node, k: usize, t: f64) void {
        const p = &n.p[k];
        var s = p.*;
        const v = m.run(&s, t, false);
        var kind = Step.set;
        var e = p.first;
        while (e != no) : (e = m.events[e].next) if (m.events[e].t >= t) {
            const x = m.events[e].kind;
            if (x == .line or x == .curve) kind = x;
            break;
        };
        m.forget(p, t);
        _ = m.plan(n, k, kind, v, t, 0);
    }
    fn follow(m: *Mixer, p: *Param, t: f64) f64 {
        return m.run(p, t, true);
    }
    /// `eat`: events that are over are given back.
    fn run(m: *Mixer, p: *Param, t: f64, eat: bool) f64 {
        while (p.first != no) {
            const i = p.first;
            const e = &m.events[i];
            if (t < e.t) switch (e.kind) {
                .set, .target => break,
                .line, .curve => {
                    const long = e.t - p.at;
                    const k = if (long > 0) std.math.clamp((t - p.at) / long, 0, 1) else 1;
                    if (e.kind == .line) return p.v + (e.v - p.v) * k;
                    return if (p.v * e.v > 0) p.v * std.math.pow(f64, e.v / p.v, k) else p.v;
                },
            };
            if (e.kind == .target) {
                p.v = glide(p, e.t);
                p.goal = e.v;
                p.tc = @max(e.c, 1e-9);
            } else {
                p.v = e.v;
                p.tc = 0;
            }
            p.at = e.t;
            p.first = e.next;
            if (eat) {
                e.next = m.event_free;
                m.event_free = i;
            }
        }
        return glide(p, t);
    }
    fn glide(p: *const Param, t: f64) f64 {
        if (p.tc == 0) return p.v;
        return p.goal + (p.v - p.goal) * @exp(-@max(0, t - p.at) / p.tc);
    }

    // Sounds

    pub fn waveOf(m: *Mixer, id: u32) ?*Wave {
        const w = &m.waves[id % max_waves];
        return if (id > 0 and w.n > 0 and id == wavePlus(w.serial, id % max_waves)) w else null;
    }
    fn wavePlus(serial: u32, slot: u32) u32 {
        return (serial *% max_waves +% max_waves) | slot;
    }
    /// Room for a sound: its number, and where its samples go, channel after
    /// channel. Sounds that nothing plays make place for it.
    pub fn wave(m: *Mixer, ch: u8, n: usize, hz: f64) ?struct { u32, []f32 } {
        const size = @as(usize, ch) * n * 4;
        if (n == 0 or ch == 0 or size > max_bytes) return null;
        while (true) {
            var oldest: ?usize = null;
            for (&m.waves, 0..) |*w, i| {
                if (w.n == 0) {
                    if (m.bytes + size > max_bytes) continue;
                    w.mem = Region.reserve(size) catch return null;
                    w.mem.need(size) catch {
                        w.mem.release();
                        return null;
                    };
                    w.* = .{ .serial = w.serial +% 1, .mem = w.mem, .ch = ch, .n = @intCast(n), .rate = hz, .used = m.rounds };
                    m.bytes += size;
                    const p: [*]f32 = @ptrCast(@alignCast(w.mem.base));
                    return .{ wavePlus(w.serial, @intCast(i)), p[0 .. ch * n] };
                }
                if ((oldest == null or w.used < m.waves[oldest.?].used) and !m.played(@intCast(i))) oldest = i;
            }
            const w = &m.waves[oldest orelse return null];
            m.bytes -= @as(usize, w.ch) * w.n * 4;
            w.mem.release();
            w.* = .{ .serial = w.serial };
        }
    }
    fn played(m: *const Mixer, slot: u32) bool {
        const id = wavePlus(m.waves[slot].serial, slot);
        for (m.nodes[0..m.top]) |*n| switch (n.kind) {
            .buffer => if (n.wave == id and n.state != .done) return true,
            .tone, .shaper => if (n.wave == id) return true,
            else => {},
        };
        return false;
    }
    fn samplesOf(w: *const Wave, c: usize) []const f32 {
        const p: [*]const f32 = @ptrCast(@alignCast(w.mem.base));
        return p[@as(usize, w.n) * @min(c, w.ch - 1) ..][0..w.n];
    }

    // Streams and recordings

    pub fn openStream(m: *Mixer, id: u32, ch: u8) ?u8 {
        for (&m.streams, 0..) |*s, i| if (!s.on) {
            var r = Region.reserve(Stream.room * 4 * @as(usize, ch)) catch return null;
            r.need(r.size) catch {
                r.release();
                return null;
            };
            s.* = .{ .on = true, .id = id, .ch = ch, .mem = r };
            return @intCast(i);
        };
        return null;
    }
    pub fn closeStream(m: *Mixer, i: u8) void {
        const s = &m.streams[i];
        s.mem.release();
        s.* = .{};
        for (m.nodes[0..m.top]) |*n| if (n.kind == .stream and n.wave == i) {
            n.state = .done;
            n.told = true;
        };
        for (&m.tapes) |*t| if (t.on and t.stream == i) {
            t.still = true;
        };
    }
    pub fn streamOf(m: *Mixer, id: u32) ?u8 {
        for (&m.streams, 0..) |*s, i| if (s.on and id > 0 and s.id == id) return @intCast(i);
        return null;
    }
    fn push(m: *Mixer, i: usize, l: []const f32, r: []const f32) void {
        const s = &m.streams[i];
        if (!s.on) return;
        for ([_][]const f32{ l, r }, 0..) |x, c| if (c < s.ch) {
            const ring = s.ring(c);
            for (x, 0..) |y, k| ring[@intCast((s.w + k) % Stream.room)] = if (s.mute) 0 else y;
        };
        for (&m.tapes) |*t| if (t.on and t.stream == i and !t.still and !t.full) {
            const size = l.len * 2 * @as(usize, s.ch);
            t.mem.need(t.n + size) catch {
                t.full = true;
                continue;
            };
            var at = t.n;
            for (l, r) |a, b| {
                const pair = [_]f32{ a, b };
                for (pair[0..s.ch]) |y| {
                    std.mem.writeInt(i16, t.mem.base[at..][0..2], short(if (s.mute) 0 else y), .little);
                    at += 2;
                }
            }
            t.n = at;
        };
        s.w += l.len;
    }
    /// What a microphone heard: 16 bit, one channel.
    pub fn feed(m: *Mixer, id: u32, samples: []const u8) void {
        m.lock.take();
        defer m.lock.give();
        const i = m.streamOf(id) orelse return;
        var at: usize = 0;
        while (at + 2 <= samples.len) {
            var x: [512]f32 = undefined;
            const n: usize = @min(x.len, (samples.len - at) / 2);
            for (x[0..n], 0..) |*y, k| y.* = @as(f32, @floatFromInt(std.mem.readInt(i16, samples[at + 2 * k ..][0..2], .little))) / 32768;
            m.push(i, x[0..n], x[0..n]);
            at += 2 * n;
        }
    }
    pub fn openTape(m: *Mixer, stream: u8) ?u8 {
        for (&m.tapes, 0..) |*t, i| if (!t.on) {
            t.* = .{ .on = true, .stream = stream, .mem = Region.reserve(1 << 30) catch return null };
            return @intCast(i);
        };
        return null;
    }
    pub fn closeTape(m: *Mixer, i: u8) void {
        m.tapes[i].mem.release();
        m.tapes[i] = .{};
    }

    // ── Mixing ──────────────────────────────────────────────────────────────

    /// Whether anything would be heard, now or when a script starts it.
    pub fn idle(m: *const Mixer) bool {
        for (m.ctxs[1..]) |*c| if (c.live and c.state == .runs) return false;
        for (m.nodes[0..m.top]) |*n| if (n.ctx == 0 and (n.kind == .player or n.kind == .stream) and n.state == .on) return false;
        return true;
    }
    /// The next frames, left and right in turn.
    pub fn mix(m: *Mixer, out: []i16) void {
        var i: usize = 0;
        while (i + 2 <= out.len) {
            // (a script gets its turn between two blocks)
            m.lock.take();
            defer m.lock.give();
            if (m.rest == block) {
                m.turn();
                m.rest = 0;
            }
            while (m.rest < block and i + 2 <= out.len) : (i += 2) {
                out[i] = short(m.last[0][m.rest]);
                out[i + 1] = short(m.last[1][m.rest]);
                m.rest += 1;
            }
        }
    }
    pub fn short(x: f32) i16 {
        return @intFromFloat(std.math.clamp(if (x == x) x * 32768 else 0, -32768, 32767));
    }
    /// `g` is heard through this one, or no longer: then nobody mixes it.
    pub fn invite(m: *Mixer, g: *Mixer, come: bool) void {
        m.lock.take();
        defer m.lock.give();
        for (&m.guests) |*x| if (x.* == g) {
            x.* = null;
        };
        if (come) for (&m.guests) |*x| if (x.* == null) {
            x.* = g;
            return;
        };
    }
    fn turn(m: *Mixer) void {
        m.last = nothing;
        for (&m.ctxs, 0..) |*c, i| if (c.live and c.state == .runs) {
            const n = m.go(@intCast(i));
            if (!n.silent) for (&m.last, &n.out) |*a, *b| {
                a.* = @as(V, a.*) + @as(V, b.*);
            };
        };
        for (m.guests) |x| if (x) |g| {
            g.lock.take();
            defer g.lock.give();
            g.late.store(m.late.load(.monotonic), .monotonic);
            g.turn();
            for (&m.last, &g.last) |*a, *b| {
                a.* = @as(V, a.*) + @as(V, b.*);
            }
            if (g.news.load(.acquire)) m.news.store(true, .release);
        };
        m.rounds += 1;
        if (m.rounds % 64 == 0) m.reap();
    }
    /// One block of a context.
    pub fn go(m: *Mixer, c: u8) *const Node {
        const x = &m.ctxs[c];
        m.tick += 1;
        _ = m.hear(x.out);
        // Also what leads nowhere goes on.
        for (0..m.top) |i| if (m.nodes[i].kind != .free and m.nodes[i].ctx == c) {
            _ = m.hear(@intCast(i));
        };
        for (0..m.top) |i| if (m.nodes[i].owes and m.nodes[i].ctx == c) {
            m.nodes[i].owes = false;
            m.store(&m.nodes[i]);
        };
        x.frames += block;
        return &m.nodes[x.out];
    }
    fn sum(m: *Mixer, first: u16, port: u8, x: *Ear, mono: *bool) bool {
        x.* = nothing;
        mono.* = true;
        var some = false;
        var e = first;
        while (e != no) : (e = m.edges[e].next) {
            const q = m.edges[e];
            if (q.port != port) continue;
            const f = m.hear(q.from);
            if (f.silent or (q.ch != both and q.ch > 1)) continue;
            some = true;
            if (q.ch == both and !f.mono) mono.* = false;
            for (x, 0..) |*o, c| o.* = @as(V, o.*) + @as(V, f.out[if (q.ch == both) c else q.ch]);
        }
        return some;
    }
    /// A parameter over the block; true: it stays the same.
    fn values(m: *Mixer, n: *Node, k: usize, out: *[block]f32) bool {
        const p = &n.p[k];
        const c = &m.ctxs[n.ctx];
        const t = m.now(n);
        const same = p.first == no and p.tc == 0;
        if (same) out.* = @splat(@floatCast(p.v)) else for (out, 0..) |*o, i| {
            o.* = @floatCast(m.follow(p, t + @as(f64, @floatFromInt(i)) / c.rate));
        }
        if (p.in == no) return same;
        var x: Ear = undefined;
        var mono = true;
        if (!m.sum(p.in, @intCast(to_param + k), &x, &mono)) return same;
        out.* = @as(V, out.*) + (@as(V, x[0]) + @as(V, x[1])) * @as(V, @splat(0.5));
        for (out) |*o| if (o.* != o.*) {
            o.* = 0;
        };
        return false;
    }
    fn atStart(m: *Mixer, n: *Node, k: usize) f32 {
        var v: [block]f32 = undefined;
        _ = m.values(n, k, &v);
        return if (std.math.isFinite(v[0])) v[0] else 0;
    }
    fn loud(x: *const Ear) bool {
        return @max(@reduce(.Max, @abs(@as(V, x[0]))), @reduce(.Max, @abs(@as(V, x[1])))) > 1e-7;
    }
    /// The frames of this block in which a source sounds.
    fn span(m: *Mixer, n: *Node) [2]usize {
        if (n.state != .on) return .{ 0, 0 };
        const t = m.now(n);
        const hz = m.ctxs[n.ctx].rate;
        const a: usize = @intFromFloat(std.math.clamp(@ceil((n.t0 - t) * hz - 1e-6), 0, block));
        const b: usize = @intFromFloat(std.math.clamp(@ceil((n.t1 - t) * hz - 1e-6), 0, block));
        if (b < block) m.finish(n);
        return .{ a, @max(a, b) };
    }
    fn finish(m: *Mixer, n: *Node) void {
        n.state = .done;
        n.told = false;
        m.news.store(true, .release);
    }
    /// A node with its sound of this block. In a loop it is that of the last.
    fn hear(m: *Mixer, i: u16) *const Node {
        const n = &m.nodes[i];
        if (n.stamp == m.tick or m.deep >= 48) return n;
        n.stamp = m.tick;
        m.deep += 1;
        defer m.deep -= 1;
        var x: Ear = nothing;
        var mono = true;
        const hz: f32 = @floatCast(m.ctxs[n.ctx].rate);
        const some = switch (n.kind) {
            .free => false,
            .out, .split => m.sum(n.in, 0, &x, &mono),
            .tap => blk: {
                const s = m.sum(n.in, 0, &x, &mono);
                m.push(n.wave, &x[0], &x[1]);
                break :blk s;
            },
            .join => blk: {
                var y: Ear = undefined;
                const l = m.sum(n.in, 0, &y, &mono);
                if (l) x[0] = (@as(V, y[0]) + @as(V, y[1])) * @as(V, @splat(0.5));
                const r = m.sum(n.in, 1, &y, &mono);
                if (r) x[1] = (@as(V, y[0]) + @as(V, y[1])) * @as(V, @splat(0.5));
                mono = false;
                break :blk l or r;
            },
            .gain => blk: {
                var v: [block]f32 = undefined;
                const s = m.sum(n.in, 0, &x, &mono);
                _ = m.values(n, 0, &v);
                if (s) for (&x) |*o| {
                    o.* = @as(V, o.*) * @as(V, v);
                };
                break :blk s;
            },
            .constant => blk: {
                var v: [block]f32 = undefined;
                _ = m.values(n, 0, &v);
                const s = m.span(n);
                @memcpy(x[0][s[0]..s[1]], v[s[0]..s[1]]);
                x[1] = x[0];
                break :blk s[1] > s[0];
            },
            .tone => m.tone(n, hz, &x),
            .buffer => m.buffer(n, hz, &x, &mono),
            .player => m.play(n, hz, &x, &mono),
            .stream => m.listen(n, &x, &mono),
            .delay => m.delay(n, hz, &x, &mono),
            .filter => blk: {
                const s = m.sum(n.in, 0, &x, &mono);
                if (!mono) n.wide = true;
                mono = !n.wide;
                break :blk m.filter(n, hz, &x) and (s or loud(&x));
            },
            .pan => blk: {
                const s = m.sum(n.in, 0, &x, &mono);
                if (s) m.pan(n, &x, mono);
                mono = false;
                break :blk s;
            },
            .squeeze => blk: {
                const s = m.sum(n.in, 0, &x, &mono);
                m.squeeze(n, hz, &x);
                break :blk s;
            },
            .shaper => blk: {
                const s = m.sum(n.in, 0, &x, &mono);
                const w = m.waveOf(n.wave) orelse break :blk s;
                w.used = m.rounds;
                const l = samplesOf(w, 0);
                const half = @as(f32, @floatFromInt(l.len - 1)) / 2;
                for (&x) |*o| for (o) |*y| {
                    const at = std.math.clamp((if (y.* == y.*) y.* else 0) + 1, 0, 2) * half;
                    const k: usize = @intFromFloat(@floor(at));
                    y.* = l[k] + (l[@min(k + 1, l.len - 1)] - l[k]) * (at - @floor(at));
                };
                break :blk s or loud(&x);
            },
            .echo => m.echo(n, &x, &mono),
            .meter => blk: {
                const s = m.sum(n.in, 0, &x, &mono);
                const l = n.floats();
                const at: usize = @intFromFloat(n.at);
                l[at..][0..block].* = (@as(V, x[0]) + @as(V, x[1])) * @as(V, @splat(0.5));
                n.at = @floatFromInt((at + block) % (1 << 15));
                break :blk s;
            },
        };
        if (some) {
            n.out = x;
            n.quiet = 0;
        } else {
            if (!n.silent) n.out = nothing;
            n.quiet += block / m.ctxs[n.ctx].rate;
        }
        n.silent = !some;
        n.mono = mono;
        return n;
    }

    fn tone(m: *Mixer, n: *Node, hz: f32, x: *Ear) bool {
        var f: [block]f32 = undefined;
        var d: [block]f32 = undefined;
        _ = m.values(n, 0, &f);
        const same = m.values(n, 1, &d);
        const s = m.span(n);
        if (s[1] <= s[0]) return false;
        const w = if (n.form == 4) m.waveOf(n.wave) else null;
        if (w) |y| y.used = m.rounds;
        var k = @exp2(d[0] / 1200);
        for (s[0]..s[1]) |i| {
            if (!same) k = @exp2(d[i] / 1200);
            const step = f[i] * k / hz;
            const dt: f32 = if (@abs(step) < 0.5) step else 0;
            const p: f32 = @floatCast(n.at);
            const e = @abs(dt);
            // (corners are bent a little, or they would ring at wrong heights)
            x[0][i] = switch (n.form) {
                1 => (if (p < 0.5) @as(f32, 1) else -1) + corner(p, e) - corner(wrap(p + 0.5), e),
                2 => 2 * wrap(p + 0.5) - 1 - corner(wrap(p + 0.5), e),
                3 => if (p < 0.25) 4 * p else if (p < 0.75) 2 - 4 * p else 4 * p - 4,
                4 => if (w) |y| blk: {
                    const l = samplesOf(y, 0);
                    const at = p * @as(f32, @floatFromInt(l.len));
                    const j = @min(l.len - 1, @as(usize, @intFromFloat(at)));
                    break :blk l[j] + (l[(j + 1) % l.len] - l[j]) * (at - @floor(at));
                } else 0,
                else => @sin(2 * std.math.pi * p),
            };
            n.at = @mod(n.at + dt, 1);
        }
        x[1] = x[0];
        return true;
    }
    fn wrap(p: f32) f32 {
        return if (p >= 1) p - 1 else p;
    }
    /// What a step at phase 0 has too much near it.
    fn corner(p: f32, dt: f32) f32 {
        if (dt <= 0) return 0;
        if (p < dt) {
            const t = p / dt;
            return t + t - t * t - 1;
        }
        if (p > 1 - dt) {
            const t = (p - 1) / dt;
            return t * t + t + t + 1;
        }
        return 0;
    }

    /// Between the samples. `loop`: behind the second it goes on at the first.
    fn between(m: *const Mixer, d: []const f32, at: f64, loop: ?[2]f64) f32 {
        const f = @floor(at);
        const i: i64 = @intFromFloat(f);
        const k: f32 = @floatCast(at - f);
        if (k < 1e-5) return if (i >= 0 and i < d.len) d[@intCast(i)] else 0;
        var s: [16]f32 = undefined;
        const end: i64 = if (loop) |l| @intFromFloat(l[1]) else @intCast(d.len);
        if (i >= 7 and i + 9 <= end and i + 9 <= d.len) s = d[@intCast(i - 7)..][0..16].* else for (&s, 0..) |*y, q| {
            var j = i - 7 + @as(i64, @intCast(q));
            if (loop) |l| if (j >= end) {
                j -= end - @as(i64, @intFromFloat(l[0]));
            };
            y.* = if (j >= 0 and j < d.len) d[@intCast(j)] else 0;
        }
        return m.weave(&s, k);
    }
    fn weave(m: *const Mixer, s: *const [16]f32, k: f32) f32 {
        // (a fraction just below 1 may have become 1)
        const p: usize = @min(31, @as(usize, @intFromFloat(k * 32)));
        const a: @Vector(16, f32) = m.sinc[p];
        const b: @Vector(16, f32) = m.sinc[p + 1];
        return @reduce(.Add, (a + (b - a) * @as(@Vector(16, f32), @splat(k * 32 - @as(f32, @floatFromInt(p))))) * @as(@Vector(16, f32), s.*));
    }
    fn buffer(m: *Mixer, n: *Node, hz: f32, x: *Ear, mono: *bool) bool {
        const speed = m.atStart(n, 0) * @exp2(m.atStart(n, 1) / 1200);
        const s = m.span(n);
        if (s[1] <= s[0]) return false;
        const w = m.waveOf(n.wave) orelse {
            m.finish(n);
            return false;
        };
        w.used = m.rounds;
        mono.* = w.ch == 1;
        const step = @as(f64, speed) * w.rate / hz;
        const end: f64 = @floatFromInt(w.n);
        var l: ?[2]f64 = null;
        if (n.loop) {
            const from = std.math.clamp(@round(n.loop0 * w.rate), 0, end);
            const to = std.math.clamp(@round(n.loop1 * w.rate), 0, end);
            l = if (to > from) .{ from, to } else .{ 0, end };
        }
        for (s[0]..s[1]) |i| {
            if (l) |q| {
                if ((step >= 0 and n.at >= q[1]) or (step < 0 and n.at < q[0])) n.at = q[0] + @mod(n.at - q[0], q[1] - q[0]);
            }
            // (a speed may be of any size, and what comes of it no number)
            if (n.left <= 0 or !(n.at > -1e15 and n.at < 1e15) or (l == null and (n.at >= end or n.at < 0))) {
                m.finish(n);
                break;
            }
            for (x[0..@min(w.ch, 2)], 0..) |*o, c| o[i] = m.between(samplesOf(w, c), n.at, l);
            n.at += step;
            n.left -= @abs(step);
        }
        if (w.ch == 1) x[1] = x[0];
        return true;
    }
    fn play(m: *Mixer, n: *Node, hz: f32, x: *Ear, mono: *bool) bool {
        const speed = m.atStart(n, 0);
        const gain = m.atStart(n, 1);
        if (n.state != .on) return false;
        const t = n.track();
        mono.* = false;
        const step = @as(f64, @max(0, speed)) * t.rate / hz;
        const end: f64 = @floatFromInt(t.frames);
        for (0..block) |i| {
            if (n.at >= end) {
                if (!n.loop or end < 1) {
                    n.at = end;
                    m.finish(n);
                    break;
                }
                n.at = if (n.at < 1e15) @mod(n.at, end) else 0;
            }
            const y = t.read(m, n.at);
            x[0][i] = y[0] * gain;
            x[1][i] = y[1] * gain;
            n.at += step;
        }
        return true;
    }
    fn listen(m: *Mixer, n: *Node, x: *Ear, mono: *bool) bool {
        const gain = m.atStart(n, 0);
        const s = &m.streams[n.wave];
        if (!s.on or n.state != .on) return false;
        var at: u64 = @intFromFloat(n.at);
        // 40 ms behind; when it has fallen far back it jumps.
        const back = 1920;
        if (at == 0 or s.w -| at > 9600) at = s.w -| back;
        if (s.w < at + block or s.w < back) return false;
        mono.* = s.ch == 1;
        for (x, 0..) |*o, c| {
            const ring = s.ring(@min(c, s.ch - 1));
            for (o, 0..) |*y, k| y.* = ring[@intCast((at + k) % Stream.room)] * gain;
        }
        n.at = @floatFromInt(at + block);
        return true;
    }
    fn delay(m: *Mixer, n: *Node, hz: f32, x: *Ear, mono: *bool) bool {
        var d: [block]f32 = undefined;
        _ = m.values(n, 0, &d);
        const most: f32 = @floatFromInt(n.size - block - 2);
        var least = most;
        for (&d) |*y| {
            y.* = std.math.clamp(if (y.* == y.*) y.* * hz else 0, 0, most);
            least = @min(least, y.*);
        }
        // Long enough: what comes in now is not heard in this block, so its
        // input may hang on its own output.
        if (least > block + 1) n.owes = true else m.store(n);
        const l = n.floats();
        const frames = m.ctxs[n.ctx].frames;
        for (0..block) |k| {
            const at = @as(f64, @floatFromInt(frames + k)) - d[k];
            const f = @floor(at);
            const i: u64 = @bitCast(@as(i64, @intFromFloat(f)));
            const b: f32 = @floatCast(at - f);
            const mask = n.size - 1;
            for (x, 0..) |*o, c| {
                const ring = l[c * n.size ..][0..n.size];
                const y = ring[@intCast(i & mask)];
                o[k] = y + (ring[@intCast((i +% 1) & mask)] - y) * b;
            }
        }
        mono.* = !n.wide;
        return loud(x);
    }
    fn store(m: *Mixer, n: *Node) void {
        var x: Ear = undefined;
        var mono = true;
        _ = m.sum(n.in, 0, &x, &mono);
        if (!mono) n.wide = true;
        const at: usize = @intCast(m.ctxs[n.ctx].frames & (n.size - 1));
        for (&x, 0..) |*o, c| @memcpy(n.floats()[c * n.size + at ..][0..block], o);
    }

    /// b0 b1 b2 a1 a2 of a filter with its values of now.
    pub fn curveOf(form: u8, hz: f64, freq: f64, detune: f64, q: f64, gain: f64) [5]f64 {
        const w = std.math.pi * std.math.clamp(freq * @exp2(detune / 1200) * 2 / hz, 1e-6, 0.99999);
        const c = @cos(w);
        const s = @sin(w);
        const a = std.math.pow(f64, 10, gain / 40);
        const wide = s / (2 * @max(q, 1e-4));
        const steep = s / (2 * std.math.pow(f64, 10, q / 20));
        const slope = 2 * @sqrt(a) * s / 2 * std.math.sqrt2;
        const x: [6]f64 = switch (form) {
            0 => .{ (1 - c) / 2, 1 - c, (1 - c) / 2, 1 + steep, -2 * c, 1 - steep },
            1 => .{ (1 + c) / 2, -1 - c, (1 + c) / 2, 1 + steep, -2 * c, 1 - steep },
            2 => .{ wide, 0, -wide, 1 + wide, -2 * c, 1 - wide },
            3 => .{ a * (a + 1 - (a - 1) * c + slope), 2 * a * (a - 1 - (a + 1) * c), a * (a + 1 - (a - 1) * c - slope), a + 1 + (a - 1) * c + slope, -2 * (a - 1 + (a + 1) * c), a + 1 + (a - 1) * c - slope },
            4 => .{ a * (a + 1 + (a - 1) * c + slope), -2 * a * (a - 1 + (a + 1) * c), a * (a + 1 + (a - 1) * c - slope), a + 1 - (a - 1) * c + slope, 2 * (a - 1 - (a + 1) * c), a + 1 - (a - 1) * c - slope },
            5 => .{ 1 + wide * a, -2 * c, 1 - wide * a, 1 + wide / a, -2 * c, 1 - wide / a },
            6 => .{ 1, -2 * c, 1, 1 + wide, -2 * c, 1 - wide },
            else => .{ 1 - wide, -2 * c, 1 + wide, 1 + wide, -2 * c, 1 - wide },
        };
        return .{ x[0] / x[3], x[1] / x[3], x[2] / x[3], x[4] / x[3], x[5] / x[3] };
    }
    fn filter(m: *Mixer, n: *Node, hz: f32, x: *Ear) bool {
        var v: [4][block]f32 = undefined;
        var same = true;
        for (&v, 0..) |*l, k| same = m.values(n, k, l) and same;
        var k: [5]f64 = undefined;
        for (0..block) |i| {
            if (i == 0 or (!same and i % 16 == 0)) k = curveOf(n.form, hz, v[0][i], v[1][i], v[2][i], v[3][i]);
            for (x, &n.z) |*o, *z| {
                const in: f64 = o[i];
                const y = k[0] * in + z[0];
                z[0] = k[1] * in - k[3] * y + z[1];
                z[1] = k[2] * in - k[4] * y;
                o[i] = @floatCast(y);
            }
        }
        for (&n.z) |*z| for (z) |*y| if (!(@abs(y.*) > 1e-15 and @abs(y.*) < 1e15)) {
            y.* = 0;
        };
        return true;
    }
    fn pan(m: *Mixer, n: *Node, x: *Ear, mono: bool) void {
        var p: [block]f32 = undefined;
        var g: [block]f32 = undefined;
        const same = m.values(n, 0, &p);
        _ = m.values(n, 1, &g);
        var a: [2]f32 = undefined;
        for (0..block) |i| {
            const q = std.math.clamp(p[i], -1, 1);
            if (i == 0 or !same) {
                const w = std.math.pi / 2.0 * (if (mono) (q + 1) / 2 else if (q <= 0) q + 1 else q);
                a = .{ @cos(w), @sin(w) };
            }
            const l = x[0][i];
            const r = x[1][i];
            x[0][i] = g[i] * (if (mono) l * a[0] else if (q <= 0) l + r * a[0] else l * a[0]);
            x[1][i] = g[i] * (if (mono) l * a[1] else if (q <= 0) r * a[1] else r + l * a[1]);
        }
    }
    /// Loud is made quieter. `level`: by how many decibels now.
    fn squeeze(m: *Mixer, n: *Node, hz: f32, x: *Ear) void {
        const top = m.atStart(n, 0);
        const knee = @max(0, m.atStart(n, 1));
        const slope = 1 / @max(1, m.atStart(n, 2)) - 1;
        const up = @exp(-1 / (hz * @max(1e-4, m.atStart(n, 3))));
        const down = @exp(-1 / (hz * @max(1e-4, m.atStart(n, 4))));
        const less = struct {
            fn f(db: f32, t: f32, k: f32, s: f32) f32 {
                if (db <= t) return 0;
                if (db < t + k) return s * (db - t) * (db - t) / (2 * k);
                return s * (db - t - k / 2);
            }
        }.f;
        const lift = -0.6 * less(0, top, knee, slope);
        for (0..block) |i| {
            const a = @max(@abs(x[0][i]), @abs(x[1][i]));
            const want = if (a > 1e-6 and a < 1e6) less(20 * @log10(a), top, knee, slope) else 0;
            const k = if (want < n.level) up else down;
            n.level = want + (n.level - want) * k;
            const g = std.math.pow(f32, 10, (n.level + lift) / 20);
            x[0][i] *= g;
            x[1][i] *= g;
        }
    }

    // The sound of a room: its answer in parts of a block, in the frequencies.

    const bins = 136;
    /// What `n.mem` holds for an answer; made before the lock is taken.
    pub fn answer(m: *Mixer, w: *const Wave, scaled: bool, hz: f64) ?struct { Region, u32 } {
        const parts: usize = @min((@as(usize, w.n) + block - 1) / block, rate / block * 20);
        var r = Region.reserve((bins * 8 * parts + 2 * block) * 4) catch return null;
        r.need(r.size) catch {
            r.release();
            return null;
        };
        const l: [*]f32 = @ptrCast(@alignCast(r.base));
        var power: f64 = 0;
        const ch = @min(w.ch, 2);
        for (0..ch) |c| for (samplesOf(w, c)) |y| {
            power += @as(f64, y) * y;
        };
        power = @sqrt(power / @as(f64, @floatFromInt(@as(usize, ch) * w.n)));
        const k: f32 = if (scaled) @floatCast(0.00125 / @max(power, 0.000125) * 44100 / hz) else 1;
        for (0..2) |c| {
            const d = samplesOf(w, c);
            for (0..parts) |i| {
                var a: [2 * block]f32 = @splat(0);
                var b: [2 * block]f32 = @splat(0);
                const from = d[i * block .. @min(d.len, (i + 1) * block)];
                for (a[0..from.len], from) |*y, z| y.* = z * k;
                m.fft(&a, &b);
                @memcpy(l[(c * parts + i) * bins ..][0 .. block + 1], a[0 .. block + 1]);
                @memcpy(l[((2 + c) * parts + i) * bins ..][0 .. block + 1], b[0 .. block + 1]);
            }
        }
        return .{ r, @intCast(parts) };
    }
    fn echo(m: *Mixer, n: *Node, x: *Ear, mono: *bool) bool {
        const some = m.sum(n.in, 0, x, mono);
        const parts: usize = n.size;
        if (parts == 0) return false;
        // (how many blocks since something came in)
        n.level = if (some) 0 else n.level + 1;
        if (n.level > @as(f32, @floatFromInt(parts + 1))) return false;
        const l = n.floats();
        const at: usize = @intFromFloat(n.at);
        const B = @Vector(bins, f32);
        for (x, 0..) |*o, c| {
            const was = l[8 * bins * parts + c * block ..][0..block];
            var a: [2 * block]f32 = undefined;
            var b: [2 * block]f32 = @splat(0);
            a[0..block].* = was.*;
            a[block..].* = o.*;
            was.* = o.*;
            m.fft(&a, &b);
            const xr = l[(4 + c) * parts * bins ..];
            const xi = l[(6 + c) * parts * bins ..];
            @memcpy(xr[at * bins ..][0 .. block + 1], a[0 .. block + 1]);
            @memcpy(xi[at * bins ..][0 .. block + 1], b[0 .. block + 1]);
            const hr = l[c * parts * bins ..];
            const hi = l[(2 + c) * parts * bins ..];
            var sr: B = @splat(0);
            var si: B = @splat(0);
            for (0..parts) |i| {
                const j = (if (at >= i) at - i else at + parts - i) * bins;
                const ar: B = xr[j..][0..bins].*;
                const ai: B = xi[j..][0..bins].*;
                const br: B = hr[i * bins ..][0..bins].*;
                const bi: B = hi[i * bins ..][0..bins].*;
                sr += ar * br - ai * bi;
                si += ar * bi + ai * br;
            }
            const yr: [bins]f32 = sr;
            const yi: [bins]f32 = si;
            for (0..block + 1) |i| {
                a[i] = yr[i];
                b[i] = yi[i];
            }
            for (block + 1..2 * block) |i| {
                a[i] = yr[2 * block - i];
                b[i] = -yi[2 * block - i];
            }
            // Backwards is the same with the two halves changed.
            m.fft(&b, &a);
            o.* = @as(V, a[block..].*) * @as(V, @splat(1.0 / (2.0 * block)));
        }
        n.at = @floatFromInt((at + 1) % parts);
        mono.* = false;
        return true;
    }

    /// Of a power of two up to 32768.
    pub fn fft(m: *const Mixer, re: []f32, im: []f32) void {
        const n = re.len;
        const bits: u5 = @intCast(@ctz(n));
        for (0..n) |i| {
            const j = @bitReverse(@as(u32, @intCast(i))) >> @intCast(@as(u6, 32) - bits);
            if (j > i) {
                std.mem.swap(f32, &re[i], &re[j]);
                std.mem.swap(f32, &im[i], &im[j]);
            }
        }
        var h: usize = 1;
        while (h < n) : (h *= 2) {
            const step = (1 << 14) / h;
            var i: usize = 0;
            while (i < n) : (i += 2 * h) for (0..h) |k| {
                const c = m.cos[k * step];
                const s = m.sin[k * step];
                const a = i + k;
                const b = a + h;
                const x = re[b] * c + im[b] * s;
                const y = im[b] * c - re[b] * s;
                re[b] = re[a] - x;
                im[b] = im[a] - y;
                re[a] += x;
                im[a] += y;
            };
        }
    }
    /// The newest samples that a meter heard.
    pub fn newest(_: *const Mixer, n: *const Node, out: []f32) void {
        const l = n.floats();
        const at: usize = @intFromFloat(n.at);
        for (out, 0..) |*y, i| y.* = l[(at + (1 << 15) - out.len + i) % (1 << 15)];
    }
    /// How loud each height is, in decibels: half as many as `size`.
    pub fn heights(m: *Mixer, n: *const Node, size: usize, smooth: f32) []const f32 {
        const re = m.re[0..size];
        const im = m.im[0..size];
        m.newest(n, re);
        for (re, 0..) |*y, i| {
            const a = 2 * std.math.pi * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(size));
            y.* *= 0.42 - 0.5 * @cos(a) + 0.08 * @cos(2 * a);
        }
        @memset(im, 0);
        m.fft(re, im);
        const was = n.floats()[1 << 15 ..][0 .. size / 2];
        for (re[0 .. size / 2], im[0 .. size / 2], was) |*a, b, *w| {
            const y = @sqrt(a.* * a.* + b * b) / @as(f32, @floatFromInt(size));
            w.* = w.* * smooth + y * (1 - smooth);
            if (!std.math.isFinite(w.*)) w.* = 0;
            a.* = if (w.* > 0) 20 * @log10(w.*) else -std.math.inf(f32);
        }
        return re[0 .. size / 2];
    }
};

/// A sound file that is read as it is played: WAV and MP3.
pub const Track = struct {
    b: []const u8,
    file: union(enum) { wav: wav_read.Info, mp3: mp3.File },
    rate: f64,
    channels: u8,
    frames: u64,
    dec: mp3.Decoder,
    /// Samples from `from` on.
    win: [2][32 + mp3.most]f32,
    from: i64,
    n: usize,
    /// The next frame of MP3.
    next: usize,
    out: [2][mp3.most]f32,

    /// Null: not a file that is known here, or no memory.
    pub fn open(b: []const u8, mem: *Region) ?*Track {
        const wav = wav_read.parse(b, b.len) catch null;
        const words = std.mem.alignForward(usize, @sizeOf(Track) + b.len, 8);
        const frames = if (wav == null) mp3.File.roomFor(b.len) else 0;
        var r = Region.reserve(words + 4 * frames) catch return null;
        r.need(r.size) catch {
            r.release();
            return null;
        };
        const t: *Track = @ptrCast(@alignCast(r.base));
        t.b = r.base[@sizeOf(Track)..][0..b.len];
        @memcpy(r.base[@sizeOf(Track)..][0..b.len], b);
        if (wav) |w| {
            t.file = .{ .wav = w };
            t.rate = @floatFromInt(w.rate);
            t.channels = @intCast(@min(w.channels, 2));
            t.frames = w.frames();
        } else {
            const room: [*]u32 = @ptrCast(@alignCast(r.base + words));
            const f = mp3.File.open(t.b, room[0..frames]) orelse {
                r.release();
                return null;
            };
            t.file = .{ .mp3 = f };
            t.rate = @floatFromInt(f.head.rate);
            t.channels = f.head.channels;
            t.frames = f.samples;
            t.dec.init();
        }
        t.n = 0;
        t.next = 0;
        t.from = std.math.minInt(i32);
        mem.* = r;
        return t;
    }
    /// Both channels at a place between its frames.
    pub fn read(t: *Track, m: *const Mixer, at: f64) [2]f32 {
        const f = @floor(at);
        const i = @as(i64, @intFromFloat(f)) - 7;
        t.reach(i);
        var o: [2]f32 = undefined;
        for (&o, &t.win) |*y, *w| {
            var s: [16]f32 = undefined;
            for (&s, 0..) |*x, k| {
                const j = i + @as(i64, @intCast(k));
                x.* = if (j < 0 or j >= t.frames) 0 else w[@intCast(j - t.from)];
            }
            y.* = if (at == f) s[7] else m.weave(&s, @floatCast(at - f));
        }
        return o;
    }
    /// So that the 16 from `i` on are there.
    fn reach(t: *Track, first_i: i64) void {
        const i = @max(0, first_i);
        const end: i64 = @intCast(t.frames);
        const to = @min(end, first_i + 16);
        if (i >= t.from and to <= t.from + @as(i64, @intCast(t.n))) return;
        if (i < t.from or i > t.from + @as(i64, @intCast(t.n)) + 4 * mp3.most) t.seek(i);
        while (t.from + @as(i64, @intCast(t.n)) < to) t.more();
    }
    fn seek(t: *Track, i: i64) void {
        t.n = 0;
        t.from = i;
        switch (t.file) {
            .wav => {},
            .mp3 => |*f| {
                const size = f.head.samples();
                t.next = @min(f.at.len, @as(usize, @intCast(i + f.skip)) / size);
                t.dec.reset();
                for (f.before(t.next)..t.next) |k| _ = t.dec.frame(f.frame(k), &t.out);
                t.from = @as(i64, @intCast(t.next * size)) - f.skip;
            },
        }
    }
    fn more(t: *Track) void {
        const keep = @min(t.n, 32);
        for (&t.win) |*w| std.mem.copyForwards(f32, w[0..keep], w[t.n - keep .. t.n]);
        t.from += @intCast(t.n - keep);
        t.n = keep;
        var got: usize = 0;
        switch (t.file) {
            .wav => |*w| {
                const size = w.frameBytes();
                const at: u64 = @intCast(t.from + @as(i64, @intCast(keep)));
                got = @intCast(@min(mp3.most, t.frames -| at));
                const d = t.b[@intCast(w.offset + at * size)..];
                for (0..got) |k| for (&t.win, 0..) |*o, c| {
                    o[keep + k] = w.sample(d[k * size ..][0..size], @min(c, w.channels - 1));
                };
            },
            .mp3 => |*f| if (t.next < f.at.len) {
                got = t.dec.frame(f.frame(t.next), &t.out);
                t.next += 1;
                for (&t.win, &t.out) |*o, *x| @memcpy(o[keep..][0..got], x[0..got]);
            },
        }
        if (got == 0) {
            got = mp3.most;
            for (&t.win) |*o| @memset(o[keep..][0..got], 0);
        }
        t.n = keep + got;
    }
};

// ── Tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;
/// The first channel of so many blocks of the first own context.
fn blocks(m: *Mixer, c: u8, out: []f32) void {
    var i: usize = 0;
    while (i < out.len) : (i += block) out[i..][0..block].* = m.go(c).out[0];
}
fn setUp() !struct { *Mixer, u8, u16 } {
    const m = try Mixer.create();
    const c = m.context(rate, true).?;
    m.ctxs[c].state = .runs;
    return .{ m, c, m.ctxs[c].out };
}
fn begin(n: *Node, t: f64) void {
    n.state = .on;
    n.t0 = t;
}
test "tones, plans, and nodes that nobody holds" {
    const m, const c, const o = try setUp();
    defer m.destroy();
    const t = m.node(.tone, c).?;
    const g = m.node(.gain, c).?;
    m.nodes[t].p[0].v = 375;
    m.nodes[g].p[0].v = 0;
    try testing.expect(m.wire(t, both, g, 0) and m.wire(g, both, o, 0));
    // From 0 to 1 in one block, then half of it from the next one on
    try testing.expect(m.plan(&m.nodes[g], 0, .set, 0, 0, 0) and m.plan(&m.nodes[g], 0, .line, 1, 128.0 / 48000.0, 0));
    try testing.expect(m.plan(&m.nodes[g], 0, .set, 0.5, 256.0 / 48000.0, 0));
    begin(&m.nodes[t], 0);
    m.nodes[t].t1 = 512.0 / 48000.0;
    var x: [640]f32 = undefined;
    blocks(m, c, &x);
    // A turn takes 128 frames.
    try testing.expectApproxEqAbs(@as(f32, 0.25), x[32], 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 1), x[160], 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 0.5), x[288], 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 0), x[520], 1e-6);
    try testing.expect(m.news.load(.acquire) and m.nodes[t].state == .done);
    m.round += 1;
    m.seen[g] = m.round;
    m.sweep();
    try testing.expect(m.nodes[t].kind == .free and m.nodes[g].kind == .gain and m.nodes[g].in == no);
    m.hold(&m.nodes[g], 0, m.now(&m.nodes[g]));
    try testing.expectEqual(@as(f64, 0.5), m.value(&m.nodes[g], 0));
}
test "a sound with loop, a delay in a loop, a filter and a room" {
    const m, const c, const o = try setUp();
    defer m.destroy();
    const id, const d = m.wave(1, 512, rate).?;
    @memset(d, 0);
    d[0] = 1;
    const b = m.node(.buffer, c).?;
    const l = m.node(.delay, c).?;
    const g = m.node(.gain, c).?;
    m.nodes[b].wave = id;
    m.nodes[b].p[0].v = 1;
    const n = &m.nodes[l];
    n.size = 1024;
    n.mem = try Region.reserve(8192);
    try n.mem.need(8192);
    n.p[0].v = 200.0 / 48000.0;
    m.nodes[g].p[0].v = 0.5;
    try testing.expect(m.wire(b, both, l, 0) and m.wire(l, both, g, 0) and m.wire(g, both, l, 0) and m.wire(l, both, o, 0));
    begin(&m.nodes[b], 3.0 / 48000.0);
    var x: [1024]f32 = undefined;
    blocks(m, c, &x);
    for ([_]usize{ 203, 403, 603 }, [_]f32{ 1, 0.5, 0.25 }) |i, y| try testing.expectApproxEqAbs(y, x[i], 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 0), x[300], 1e-6);
    // The room answers with what it got, 5 frames and 300 frames later.
    d[0] = 0;
    d[5] = 1;
    d[300] = 0.5;
    const e = &m.nodes[m.node(.echo, c).?];
    e.mem, e.size = m.answer(m.waveOf(id).?, false, rate).?;
    var y: Ear = nothing;
    y[0][100] = 1;
    var all: [512]f32 = undefined;
    for (0..4) |i| {
        // (straight in, as no node could)
        const k = m.node(.constant, c).?;
        m.nodes[k].stamp = std.math.maxInt(u64);
        m.nodes[k].silent = false;
        m.nodes[k].out = if (i == 0) y else nothing;
        m.tick = std.math.maxInt(u64);
        m.cutAll(&e.in, null);
        e.in = no;
        const to: u16 = @intCast((@intFromPtr(e) - @intFromPtr(&m.nodes)) / @sizeOf(Node));
        try testing.expect(m.wire(k, both, to, 0));
        var z: Ear = undefined;
        var mono = true;
        try testing.expect(m.echo(e, &z, &mono));
        all[i * block ..][0..block].* = z[0];
    }
    for (all, 0..) |v, i| try testing.expectApproxEqAbs(@as(f32, if (i == 105) 1 else if (i == 400) 0.5 else 0), v, 1e-4);
    // A low pass lets what stands still through, and nothing of the highest.
    const k = Mixer.curveOf(0, rate, 1000, 0, 0, 0);
    try testing.expectApproxEqAbs(@as(f64, 1), (k[0] + k[1] + k[2]) / (1 + k[3] + k[4]), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0), k[0] - k[1] + k[2], 1e-9);
}
test "files are played at their own speed, and streams recorded" {
    const m, const c, const o = try setUp();
    defer m.destroy();
    const p = m.node(.player, c).?;
    const n = &m.nodes[p];
    const t = Track.open(@embedFile("tone.mp3"), &n.mem).?;
    try testing.expectEqual(@as(u64, 22050), t.frames);
    n.p[0].v = 1;
    n.p[1].v = 1;
    try testing.expect(m.wire(p, both, o, 0));
    const s = m.openStream(7, 1).?;
    const r = m.openTape(s).?;
    // The left channel is 440 Hz at half of the loudness, also after a jump.
    for ([_]f64{ 0, 0.3 }) |from| {
        begin(n, 0);
        n.at = from * 44100;
        var x: [4096]f32 = undefined;
        blocks(m, c, &x);
        var off: f64 = 0;
        for (x[1024..], 1024..) |y, i| {
            const w = 0.5 * @sin(2 * std.math.pi * 440 * (from + @as(f64, @floatFromInt(i)) / rate));
            off += (y - w) * (y - w);
        }
        try testing.expect(@sqrt(off / 3072) < 0.03);
    }
    m.feed(7, "\x00\x40\x00\xc0");
    try testing.expectEqualSlices(u8, "\x00\x40\x00\xc0", m.tapes[r].mem.base[0..m.tapes[r].n]);
    // A meter hears the height of a tone.
    const w = m.node(.tone, c).?;
    m.nodes[w].p[0].v = 3000;
    begin(&m.nodes[w], 0);
    const q = m.node(.meter, c).?;
    m.nodes[q].mem = try Region.reserve(3 << 16);
    try m.nodes[q].mem.need(3 << 16);
    try testing.expect(m.wire(w, both, q, 0));
    var x: [4096]f32 = undefined;
    blocks(m, c, &x);
    const h = m.heights(&m.nodes[q], 2048, 0);
    var best: usize = 0;
    for (h, 0..) |y, i| if (y > h[best]) {
        best = i;
    };
    try testing.expectEqual(@as(usize, 128), best);
    var out: [2000]i16 = undefined;
    m.mix(&out);
}
