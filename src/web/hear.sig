//! What sound.js calls for: the nodes of the mixer, players, streams,
//! recordings, the microphone and the camera. Numbers are made of the
//! arguments before the lock is taken: a script may run while they are.
const std = @import("std");
const js = @import("js");
const page = @import("page.sig");
const bind = @import("bind.sig");
const sound = @import("sound.sig");
const dom = @import("dom.sig");
const Page = page.Page;
const Media = page.Media;
const Mixer = sound.Mixer;
const Region = js.heap.Region;
const Vm = js.Vm;
const Value = js.Value;
const Object = js.Object;
const Error = js.Error;
const arg = js.builtins.arg;

pub fn install(vm: *Vm, o: *Object) Error!void {
    const h = try vm.newObject();
    inline for (@typeInfo(Do).@"struct".decl_names) |name| try vm.method(h, name, @field(Do, name), 0);
    try vm.setHidden(o, "sound", Value.obj(h));
}

/// 0 for what is no number that can be used.
fn real(vm: *Vm, a: []const Value, i: usize) Error!f64 {
    const x = try vm.toNumber(arg(a, i));
    return if (std.math.isFinite(x)) x else 0;
}
fn whole(vm: *Vm, a: []const Value, i: usize, most: u32) Error!u32 {
    return @intFromFloat(std.math.clamp(try real(vm, a, i), 0, @as(f64, @floatFromInt(most))));
}
const Held = struct {
    m: *Mixer,
    i: u16,
    n: *sound.Node,
    fn give(h: Held) void {
        h.m.lock.give();
    }
};
/// The node behind a handle; the lock is held until `give`.
fn take(vm: *Vm, x: Value) Error!Held {
    const l = bind.soundOf(x) orelse return vm.throw(.TypeError, "Illegal invocation: this is not a node of sound", .{});
    const m = try Page.of(vm).mixer();
    m.lock.take();
    const n = &m.nodes[l.mode];
    if (n.kind == .free or n.serial != l.version) {
        m.lock.give();
        return vm.throw(.Error, "This node of sound is gone", .{});
    }
    return .{ .m = m, .i = @intCast(l.mode), .n = n };
}
/// A place for one more: what scripts dropped is given back when all are
/// taken. The lock is not held after it.
fn handleOf(vm: *Vm, m: *Mixer, i: u16) Error!Value {
    const x = try bind.soundHandle(vm, i, m.nodes[i].serial);
    // (making it may have collected)
    m.seen[i] = m.round;
    return x;
}
/// With the lock held, before and after.
fn newNode(vm: *Vm, m: *Mixer, kind: sound.Kind, ctx: u8) ?u16 {
    if (m.node(kind, ctx)) |i| return i;
    m.lock.give();
    vm.collect();
    m.lock.take();
    m.sweep();
    return m.node(kind, ctx);
}
fn room(size: usize) ?Region {
    var r = Region.reserve(size) catch return null;
    r.need(size) catch {
        r.release();
        return null;
    };
    return r;
}
/// Bytes of a typed array of 32 bit numbers with comma.
fn floats(x: Value) ?[]u8 {
    const o = x.as(.typed) orelse return null;
    if (o.d.typed.type != @intFromEnum(js.object.Type.f32)) return null;
    return js.object.typedBytes(o);
}
fn at(b: []const u8, i: usize) f32 {
    return @bitCast(b[i * 4 ..][0..4].*);
}
fn set(b: []u8, i: usize, x: f32) void {
    b[i * 4 ..][0..4].* = @bitCast(x);
}
fn elementOf(vm: *Vm, x: Value) Error!*dom.Node {
    return dom.Node.from(x) orelse vm.throw(.TypeError, "Illegal invocation: this is not a node", .{});
}

const Do = struct {
    /// Asks to be heard. null: nobody has said yet whether it may.
    pub fn open(vm: *Vm, _: Value, _: []const Value) Error!Value {
        return if (try Page.of(vm).openSound()) |x| Value.boolean(x) else Value.nil;
    }
    pub fn heard(vm: *Vm, _: Value, _: []const Value) Error!Value {
        const m = Page.of(vm).sound orelse return Value.boolean(false);
        return Value.boolean(m.heard orelse false);
    }
    /// Seconds from mixing to hearing.
    pub fn late(vm: *Vm, _: Value, _: []const Value) Error!Value {
        const m = Page.of(vm).sound orelse return Value.int(0);
        return Value.num(@as(f64, @floatFromInt(m.late.load(.monotonic))) / 1e6);
    }
    pub fn secure(vm: *Vm, _: Value, _: []const Value) Error!Value {
        return Value.boolean(Page.of(vm).isSafe());
    }

    // Contexts

    pub fn context(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const hz = try real(vm, a, 0);
        const m = try Page.of(vm).mixer();
        m.lock.take();
        defer m.lock.give();
        if (m.context(hz, arg(a, 1).truthy())) |c| return Value.int(c);
        m.lock.give();
        vm.collect();
        m.lock.take();
        m.sweep();
        return if (m.context(hz, arg(a, 1).truthy())) |c| Value.int(c) else Value.nil;
    }
    /// 0 still, 1 runs, 2 is closed.
    pub fn state(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const c = try whole(vm, a, 0, 15);
        const x = try whole(vm, a, 1, 2);
        const m = try Page.of(vm).mixer();
        m.lock.take();
        defer m.lock.give();
        if (c == 0 or m.ctxs[c].state == .free) return Value.undef;
        if (x == 2) m.close(@intCast(c)) else if (m.ctxs[c].state != .closed) m.ctxs[c].state = if (x == 1) .runs else .still;
        return Value.undef;
    }
    pub fn time(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const c = try whole(vm, a, 0, 15);
        const m = try Page.of(vm).mixer();
        m.lock.take();
        defer m.lock.give();
        return Value.num(@as(f64, @floatFromInt(m.ctxs[c].frames)) / m.ctxs[c].rate);
    }
    /// The node where all of a context ends.
    pub fn end(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const c = try whole(vm, a, 0, 15);
        const m = try Page.of(vm).mixer();
        return handleOf(vm, m, m.ctxs[c].out);
    }
    /// Goes on with a context that nobody hears, for some milliseconds; how
    /// many frames are done.
    pub fn render(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const c = try whole(vm, a, 0, 15);
        var from: usize = try whole(vm, a, 2, 1 << 30);
        const l = arg(a, 1).as(.array) orelse return Value.count(from);
        const p = Page.of(vm);
        const m = try p.mixer();
        const n = l.d.array.used;
        var out: [2][]u8 = @splat(&.{});
        for (js.object.itemsOf(l)[0..@min(n, 2)], 0..) |x, i| out[i] = floats(x) orelse return Value.count(from);
        const frames = out[0].len / 4;
        const begun = p.out.mono(p.out.ctx);
        while (from < frames) : (from += sound.block) {
            m.lock.take();
            defer m.lock.give();
            const q = m.go(@intCast(c));
            for (0..@min(sound.block, frames - from)) |i| {
                if (n == 1) set(out[0], from + i, (q.out[0][i] + q.out[1][i]) / 2) else for (&out, &q.out) |o, *y| {
                    if (from + i < o.len / 4) set(o, from + i, y[i]);
                }
            }
            if (from % (sound.block * 64) == 0 and p.out.mono(p.out.ctx) - begun > 15) {
                from += sound.block;
                break;
            }
        }
        return Value.count(@min(from, frames));
    }

    // Nodes

    /// Kind, context, and what it is made with: frames of a delay, the slot
    /// of a stream.
    pub fn node(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const kind: sound.Kind = @enumFromInt(std.math.clamp(try whole(vm, a, 0, 255), @intFromEnum(sound.Kind.gain), @intFromEnum(sound.Kind.tap)));
        const c = try whole(vm, a, 1, 15);
        const x = try whole(vm, a, 2, 1 << 23);
        const m = try Page.of(vm).mixer();
        var size: u32 = 0;
        const mem: Region = switch (kind) {
            .delay => blk: {
                size = std.math.ceilPowerOfTwo(u32, x + sound.block + 2) catch return Value.nil;
                break :blk room(@as(usize, size) * 8) orelse return Value.nil;
            },
            .meter => room(3 << 16) orelse return Value.nil,
            else => .{},
        };
        m.lock.take();
        const i = newNode(vm, m, kind, @intCast(c)) orelse {
            m.lock.give();
            var r = mem;
            r.release();
            return Value.nil;
        };
        const n = &m.nodes[i];
        n.mem = mem;
        n.size = size;
        switch (kind) {
            .delay => n.tail = @as(f64, @floatFromInt(size)) / m.ctxs[c].rate,
            .filter => n.tail = 1,
            .squeeze => n.tail = 0.5,
            .stream, .tap => {
                n.wave = @min(x, m.streams.len - 1);
                n.state = .on;
            },
            else => {},
        }
        m.lock.give();
        return handleOf(vm, m, i);
    }
    /// The number that `news` calls it by.
    pub fn index(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const l = bind.soundOf(arg(a, 0)) orelse return vm.throw(.TypeError, "Illegal invocation: this is not a node of sound", .{});
        return Value.count(l.mode);
    }
    /// from, channel, to, port. False: there is no more room.
    pub fn wire(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const ch = try whole(vm, a, 1, 255);
        const port = try whole(vm, a, 3, sound.to_param + 4);
        const to = bind.soundOf(arg(a, 2)) orelse return Value.boolean(false);
        const h = try take(vm, arg(a, 0));
        defer h.give();
        const t = &h.m.nodes[to.mode];
        if (t.serial != to.version or t.kind == .free or t.ctx != h.n.ctx) return Value.boolean(false);
        return Value.boolean(h.m.wire(h.i, @intCast(ch), @intCast(to.mode), @intCast(port)));
    }
    /// The same; undefined: whichever.
    pub fn unwire(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const ch: ?u8 = if (arg(a, 1).isUndef()) null else @intCast(try whole(vm, a, 1, 255));
        const port: ?u8 = if (arg(a, 3).isUndef()) null else @intCast(try whole(vm, a, 3, 255));
        const to: ?u16 = if (bind.soundOf(arg(a, 2))) |l| @intCast(l.mode) else null;
        const h = try take(vm, arg(a, 0));
        defer h.give();
        h.m.unwire(h.i, ch, to, port);
        return Value.undef;
    }
    /// Moves a player or a stream into another context.
    pub fn move(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const c = try whole(vm, a, 1, 15);
        const h = try take(vm, arg(a, 0));
        defer h.give();
        h.m.unwire(h.i, null, null, null);
        h.n.ctx = @intCast(c);
        return Value.undef;
    }
    pub fn form(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const x = try whole(vm, a, 1, 7);
        const h = try take(vm, arg(a, 0));
        defer h.give();
        h.n.form = @intCast(x);
        return Value.undef;
    }
    pub fn use(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const id = try whole(vm, a, 1, std.math.maxInt(u32));
        const h = try take(vm, arg(a, 0));
        defer h.give();
        if (h.n.kind == .buffer or h.n.kind == .tone or h.n.kind == .shaper) h.n.wave = id;
        return Value.undef;
    }
    /// How much quieter it makes it now, in decibels.
    pub fn level(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const h = try take(vm, arg(a, 0));
        defer h.give();
        return Value.num(h.n.level);
    }

    // Parameters: a node and a number

    pub fn value(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const k = try whole(vm, a, 1, 4);
        const h = try take(vm, arg(a, 0));
        defer h.give();
        return Value.num(h.m.value(h.n, k));
    }
    pub fn put(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const k = try whole(vm, a, 1, 4);
        const x = try real(vm, a, 2);
        const h = try take(vm, arg(a, 0));
        defer h.give();
        h.m.put(h.n, k, x);
        return Value.undef;
    }
    /// How (0 set, 1 line, 2 curve, 3 towards), value, time, and of 3 how slowly.
    pub fn plan(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const k = try whole(vm, a, 1, 4);
        const how: sound.Step = @enumFromInt(try whole(vm, a, 2, 3));
        const x = try real(vm, a, 3);
        const t = try real(vm, a, 4);
        const c = try real(vm, a, 5);
        const h = try take(vm, arg(a, 0));
        defer h.give();
        return Value.boolean(h.m.plan(h.n, k, how, x, t, c));
    }
    /// `hold`: its value of then stays.
    pub fn forget(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const k = try whole(vm, a, 1, 4);
        const t = try real(vm, a, 2);
        const h = try take(vm, arg(a, 0));
        defer h.give();
        if (arg(a, 3).truthy()) h.m.hold(h.n, k, t) else h.m.forget(&h.n.p[k], t);
        return Value.undef;
    }

    // Sources

    /// When, from which second of its sound, and for how many seconds.
    pub fn start(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const t = try real(vm, a, 1);
        const from = @max(0, try real(vm, a, 2));
        const long: ?f64 = if (arg(a, 3).isUndef()) null else try real(vm, a, 3);
        const h = try take(vm, arg(a, 0));
        defer h.give();
        const n = h.n;
        n.state = .on;
        n.told = false;
        n.t0 = @max(t, h.m.now(n));
        if (n.kind == .buffer) if (h.m.waveOf(n.wave)) |w| {
            n.at = from * w.rate;
            if (long) |x| n.left = x * w.rate;
        };
        return Value.undef;
    }
    pub fn stop(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const t = try real(vm, a, 1);
        const h = try take(vm, arg(a, 0));
        defer h.give();
        h.n.t1 = t;
        return Value.undef;
    }
    pub fn loop(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const from = try real(vm, a, 2);
        const to = try real(vm, a, 3);
        const h = try take(vm, arg(a, 0));
        defer h.give();
        h.n.loop = arg(a, 1).truthy();
        h.n.loop0 = from;
        h.n.loop1 = to;
        return Value.undef;
    }
    /// The numbers of those that have ended since it was asked last.
    pub fn news(vm: *Vm, _: Value, _: []const Value) Error!Value {
        const m = try Page.of(vm).mixer();
        var l: [2048]u16 = undefined;
        var n: usize = 0;
        m.lock.take();
        for (m.nodes[0..m.top], 0..) |*x, i| if (x.kind != .free and x.state == .done and !x.told) {
            x.told = true;
            l[n] = @intCast(i);
            n += 1;
        };
        m.lock.give();
        const o = try vm.newArray(n);
        for (l[0..n]) |i| try js.object.append(vm, o, Value.int(i));
        return Value.obj(o);
    }

    // Sounds

    /// Gives the mixer samples: a list with an array of numbers for each
    /// channel, how many a second, and what it was called before. 0: no room.
    pub fn wave(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const hz = try real(vm, a, 1);
        const id = try whole(vm, a, 2, std.math.maxInt(u32));
        const l = arg(a, 0).as(.array) orelse return Value.int(0);
        const ch = l.d.array.used;
        if (ch == 0 or ch > 32 or hz < 1) return Value.int(0);
        var from: [32][]const u8 = undefined;
        for (js.object.itemsOf(l)[0..ch], 0..) |x, c| {
            from[c] = floats(x) orelse return Value.int(0);
            if (from[c].len != from[0].len) return Value.int(0);
        }
        const n = from[0].len / 4;
        if (n == 0) return Value.int(0);
        const m = try Page.of(vm).mixer();
        if (m.waveOf(id)) |w| if (w.n == n and w.ch == ch and w.rate == hz) {
            const b = w.mem.base[0 .. n * 4 * ch];
            if (for (0..ch) |c| {
                if (!std.mem.eql(u8, b[c * n * 4 ..][0 .. n * 4], from[c])) break false;
            } else true) return Value.count(id);
        };
        m.lock.take();
        const r = m.wave(@intCast(ch), n, hz);
        m.lock.give();
        const to = r orelse return Value.int(0);
        const b = std.mem.sliceAsBytes(to[1]);
        for (from[0..ch], 0..) |x, c| @memcpy(b[c * n * 4 ..][0 .. n * 4], x);
        return Value.count(to[0]);
    }
    /// The sound of a room for an echo.
    pub fn echo(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const id = try whole(vm, a, 1, std.math.maxInt(u32));
        const h = try take(vm, arg(a, 0));
        const hz = h.m.ctxs[h.n.ctx].rate;
        const is_echo = h.n.kind == .echo;
        const w = h.m.waveOf(id);
        h.give();
        if (!is_echo) return Value.undef;
        // (sounds only go when a script asks for room)
        const made = if (w) |x| h.m.answer(x, arg(a, 2).truthy(), hz) else null;
        h.m.lock.take();
        defer h.m.lock.give();
        h.n.mem.release();
        h.n.mem = if (made) |x| x[0] else .{};
        h.n.size = if (made) |x| x[1] else 0;
        h.n.at = 0;
        h.n.tail = @as(f64, @floatFromInt(h.n.size)) * sound.block / hz;
        return Value.boolean(made != null);
    }
    /// What a meter heard. 0 samples, 1 the same in bytes, 2 heights in
    /// decibels, 3 the same in bytes; then where to, the size, how smooth,
    /// and the decibels of 0 and 255.
    pub fn read(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const what = try whole(vm, a, 1, 3);
        const o = arg(a, 2).as(.typed) orelse return vm.throw(.TypeError, "The argument is not an array of numbers", .{});
        const size = std.math.clamp(std.math.floorPowerOfTwo(u32, @max(32, try whole(vm, a, 3, 32768))), 32, 32768);
        const smooth: f32 = @floatCast(try real(vm, a, 4));
        const lo: f32 = @floatCast(try real(vm, a, 5));
        const hi: f32 = @floatCast(try real(vm, a, 6));
        const to = js.object.typedBytes(o);
        const wide = what % 2 == 0;
        if (wide and floats(arg(a, 2)) == null) return vm.throw(.TypeError, "The argument is not a Float32Array", .{});
        const h = try take(vm, arg(a, 0));
        defer h.give();
        if (h.n.kind != .meter) return Value.undef;
        const l: []const f32 = if (what < 2) blk: {
            h.m.newest(h.n, h.m.re[0..size]);
            break :blk h.m.re[0..size];
        } else h.m.heights(h.n, size, std.math.clamp(smooth, 0, 1));
        for (l, 0..) |x, i| {
            if (i >= if (wide) to.len / 4 else to.len) break;
            if (wide) set(to, i, x) else to[i] = @intFromFloat(std.math.clamp(if (what == 1) 128 * (1 + (if (x == x) x else 0)) else if (hi > lo) 255 * (@max(x, -1000) - lo) / (hi - lo) else 0, 0, 255));
        }
        return Value.undef;
    }
    /// One turn of a tone with these heights, as 4096 samples.
    pub fn turn(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const x = floats(arg(a, 0)) orelse return Value.nil;
        const y = floats(arg(a, 1)) orelse return Value.nil;
        const m = try Page.of(vm).mixer();
        const o = try js.typed.new(vm, .f32, 4096);
        const re = m.re[0..4096];
        const im = m.im[0..4096];
        @memset(re, 0);
        @memset(im, 0);
        for (1..@max(1, @min(@min(x.len, y.len) / 4, 1024))) |i| {
            re[i] = at(x, i);
            im[i] = -at(y, i);
        }
        m.fft(im, re);
        var most: f32 = 0;
        for (re) |z| most = @max(most, @abs(z));
        const k = if (arg(a, 2).truthy() and most > 0) 1 / most else 1;
        const to = js.object.typedBytes(o);
        for (re, 0..) |z, i| set(to, i, z * k);
        return Value.obj(o);
    }
    /// How a filter changes heights: where, and places for how loud and
    /// which way turned.
    pub fn response(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const f = floats(arg(a, 1)) orelse return Value.boolean(false);
        const x = floats(arg(a, 2)) orelse return Value.boolean(false);
        const y = floats(arg(a, 3)) orelse return Value.boolean(false);
        if (x.len != f.len or y.len != f.len) return Value.boolean(false);
        const h = try take(vm, arg(a, 0));
        defer h.give();
        const hz = h.m.ctxs[h.n.ctx].rate;
        const k = Mixer.curveOf(h.n.form, hz, h.m.value(h.n, 0), h.m.value(h.n, 1), h.m.value(h.n, 2), h.m.value(h.n, 3));
        for (0..f.len / 4) |i| {
            const g: f64 = at(f, i);
            if (!(g >= 0 and g <= hz / 2)) {
                set(x, i, std.math.nan(f32));
                set(y, i, std.math.nan(f32));
                continue;
            }
            const w = 2 * std.math.pi * g / hz;
            const c = [2]f64{ @cos(w), @cos(2 * w) };
            const s = [2]f64{ @sin(w), @sin(2 * w) };
            const tr = k[0] + k[1] * c[0] + k[2] * c[1];
            const ti = -(k[1] * s[0] + k[2] * s[1]);
            const br = 1 + k[3] * c[0] + k[4] * c[1];
            const bi = -(k[3] * s[0] + k[4] * s[1]);
            const b = br * br + bi * bi;
            const r = (tr * br + ti * bi) / b;
            const j = (ti * br - tr * bi) / b;
            set(x, i, @floatCast(@sqrt(r * r + j * j)));
            set(y, i, @floatCast(std.math.atan2(j, r)));
        }
        return Value.boolean(true);
    }
    /// The samples of a sound file, so many a second: a list of arrays, or
    /// null when it is of no kind that is known here.
    pub fn decode(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const hz = try real(vm, a, 1);
        const p = Page.of(vm);
        const m = try p.mixer();
        if (hz < 1) return Value.nil;
        const begun = p.out.mono(p.out.ctx);
        // The time that it takes is not the script's.
        defer p.deadline += p.out.mono(p.out.ctx) - begun;
        var mem: Region = .{};
        const t = sound.Track.open(js.object.typedBytes(arg(a, 0).as(.typed) orelse return Value.nil), &mem) orelse return Value.nil;
        defer mem.release();
        const step = t.rate / hz;
        const frames: usize = @intFromFloat(@min(1e9, @ceil(@as(f64, @floatFromInt(t.frames)) / step)));
        if (frames == 0) return Value.nil;
        if (frames * t.channels * 4 > 200 << 20) {
            p.say(.warn, "This sound is too long to be decoded at once; an audio element can play it.");
            return Value.nil;
        }
        const l = try vm.newArray(2);
        var to: [2][]u8 = @splat(&.{});
        for (0..@min(2, t.channels)) |c| {
            const o = try js.typed.new(vm, .f32, frames);
            try js.object.append(vm, l, Value.obj(o));
            to[c] = js.object.typedBytes(o);
        }
        for (0..frames) |i| {
            if (i % (1 << 16) == 0 and p.out.stopping(p.out.ctx)) break;
            const y = t.read(m, @as(f64, @floatFromInt(i)) * step);
            set(to[0], i, y[0]);
            if (to[1].len > 0) set(to[1], i, y[1]);
        }
        return Value.obj(l);
    }

    // Players of <audio>

    /// Of the bytes of a sound file: the node and its seconds, or null.
    pub fn player(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const b = arg(a, 0).as(.typed) orelse return Value.nil;
        const m = try Page.of(vm).mixer();
        var mem: Region = .{};
        const t = sound.Track.open(js.object.typedBytes(b), &mem) orelse return Value.nil;
        const long = @as(f64, @floatFromInt(t.frames)) / t.rate;
        m.lock.take();
        const i = newNode(vm, m, .player, 0) orelse {
            m.lock.give();
            mem.release();
            return Value.nil;
        };
        const n = &m.nodes[i];
        n.mem = mem;
        n.p[0].v = 1;
        n.p[1].v = 1;
        m.lock.give();
        return Value.obj(try vm.arrayOf(&.{ try handleOf(vm, m, i), Value.num(long) }));
    }
    pub fn play(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const h = try take(vm, arg(a, 0));
        defer h.give();
        h.n.state = if (arg(a, 1).truthy()) .on else .idle;
        h.n.told = false;
        return Value.undef;
    }
    pub fn seek(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const x = try real(vm, a, 1);
        const h = try take(vm, arg(a, 0));
        defer h.give();
        if (h.n.kind != .player) return Value.undef;
        const t = h.n.track();
        h.n.at = std.math.clamp(@round(x * t.rate), 0, @as(f64, @floatFromInt(t.frames)));
        return Value.undef;
    }
    /// Where a player is, in seconds.
    pub fn place(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const h = try take(vm, arg(a, 0));
        defer h.give();
        return if (h.n.kind == .player) Value.num(h.n.at / h.n.track().rate) else Value.int(0);
    }
    /// What the strip of an <audio controls> shows: it plays, where, how
    /// long, how loud.
    pub fn show(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const n = try elementOf(vm, arg(a, 0));
        if (!n.isEl(.audio)) return Value.undef;
        const p = Page.of(vm);
        if (n.extra == null) {
            const m = &(p.mem.alloc(Media, 1) catch return vm.outOfMemory())[0];
            m.* = .{ .kind = .sound, .state = .broken };
            n.extra = m;
        }
        const m: *Media = @ptrCast(@alignCast(n.extra.?));
        m.plays = arg(a, 1).truthy();
        m.at = @floatCast(try real(vm, a, 2));
        m.long = @floatCast(try real(vm, a, 3));
        m.loud = @floatCast(try real(vm, a, 4));
        p.doc.soil(.paint);
        return Value.undef;
    }
    /// Asks for a sound file.
    pub fn load(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const mark = p.work.used;
        defer p.work.used = mark;
        const u = try bind.utf8(p, try vm.toFlat(arg(a, 0)));
        return Value.count(p.want(.{ .call = arg(a, 1) }, .{ .id = 0, .what = .media, .url = u }) catch return vm.outOfMemory());
    }

    // Streams: slots of the mixer

    /// The slot of a microphone, or -1.
    pub fn slot(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const id = try whole(vm, a, 0, std.math.maxInt(u32));
        const m = try Page.of(vm).mixer();
        m.lock.take();
        defer m.lock.give();
        return if (m.streamOf(id)) |i| Value.int(i) else Value.int(-1);
    }
    /// A slot for what a node gives; null: none is free.
    pub fn stream(vm: *Vm, _: Value, _: []const Value) Error!Value {
        const m = try Page.of(vm).mixer();
        m.lock.take();
        defer m.lock.give();
        return if (m.openStream(0, 2)) |i| Value.int(i) else Value.nil;
    }
    pub fn mute(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const i = try whole(vm, a, 0, 15);
        const m = try Page.of(vm).mixer();
        m.lock.take();
        defer m.lock.give();
        m.streams[i].mute = arg(a, 1).truthy();
        return Value.undef;
    }
    /// Records a slot: the number of the recording and its channels.
    pub fn record(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const i = try whole(vm, a, 0, 15);
        const m = try Page.of(vm).mixer();
        m.lock.take();
        const t = if (m.streams[i].on) m.openTape(@intCast(i)) else null;
        const ch = m.streams[i].ch;
        m.lock.give();
        return if (t) |x| Value.obj(try vm.arrayOf(&.{ Value.int(x), Value.int(ch) })) else Value.nil;
    }
    /// What it has recorded since the last time; null: its memory was full.
    pub fn recorded(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const i = try whole(vm, a, 0, 7);
        const m = try Page.of(vm).mixer();
        const t = &m.tapes[i];
        if (!t.on) return Value.nil;
        m.lock.take();
        const n = t.n;
        m.lock.give();
        // (more may come meanwhile, behind it)
        const o = try js.typed.new(vm, .u8, n);
        m.lock.take();
        defer m.lock.give();
        @memcpy(js.object.typedBytes(o), t.mem.base[0..n]);
        std.mem.copyForwards(u8, t.mem.base[0 .. t.n - n], t.mem.base[n..t.n]);
        t.n -= n;
        if (t.full and n == 0) return Value.nil;
        t.full = false;
        return Value.obj(o);
    }
    pub fn rest(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const i = try whole(vm, a, 0, 7);
        const m = try Page.of(vm).mixer();
        m.lock.take();
        defer m.lock.give();
        m.tapes[i].still = arg(a, 1).truthy();
        return Value.undef;
    }
    pub fn unrecord(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const i = try whole(vm, a, 0, 7);
        const m = try Page.of(vm).mixer();
        m.lock.take();
        defer m.lock.give();
        m.closeTape(@intCast(i));
        return Value.undef;
    }

    // The microphone and the camera

    /// 0: there is nobody to ask.
    pub fn ask(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const f = p.out.media orelse return Value.int(0);
        const mark = p.work.used;
        defer p.work.used = mark;
        const w = try whole(vm, a, 2, 1 << 16);
        const h = try whole(vm, a, 3, 1 << 16);
        const fps = try whole(vm, a, 4, 1000);
        const mic_id = try bind.utf8(p, try vm.toFlat(arg(a, 5)));
        const camera_id = try bind.utf8(p, try vm.toFlat(arg(a, 6)));
        _ = try p.mixer();
        p.ask_id = p.next_id;
        p.next_id += 1;
        f(p.out.ctx, .{ .ask = .{ .id = p.ask_id, .mic = arg(a, 0).truthy(), .camera = arg(a, 1).truthy(), .w = w, .h = h, .fps = fps, .mic_id = mic_id, .camera_id = camera_id } });
        return Value.count(p.ask_id);
    }
    pub fn list(vm: *Vm, _: Value, _: []const Value) Error!Value {
        const p = Page.of(vm);
        const f = p.out.media orelse return Value.int(0);
        const id = p.next_id;
        p.next_id += 1;
        f(p.out.ctx, .{ .list = id });
        return Value.count(id);
    }
    pub fn drop(vm: *Vm, _: Value, a: []const Value) Error!Value {
        Page.of(vm).stopStream(try whole(vm, a, 0, std.math.maxInt(u32)));
        return Value.undef;
    }
    /// Shows a camera in an element (0: none). With the third it stays at the
    /// picture of now. True: there is a picture.
    pub fn film(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const n = try elementOf(vm, arg(a, 0));
        const id = try whole(vm, a, 1, std.math.maxInt(u32));
        if (!n.isEl(.video)) return Value.boolean(false);
        const p = Page.of(vm);
        const e = p.eyeOf(id);
        // A picture that stood still is given back.
        if (n.extra) |y| {
            const old: *Media = @ptrCast(@alignCast(y));
            const own = for (&p.eyes) |*z| {
                if (old == &z.m) break true;
            } else false;
            if (!own and old.px.len > 0) _ = p.pixels.add(&p.mem, old.px) catch return vm.outOfMemory();
        }
        n.extra = if (e) |x| &x.m else null;
        p.doc.soil(.layout);
        const x = e orelse return Value.boolean(false);
        if (x.m.state == .ready and arg(a, 2).truthy()) {
            const m = &(p.mem.alloc(Media, 1) catch return vm.outOfMemory())[0];
            m.* = x.m;
            m.px = p.pixelRoom(x.m.px.len) catch return vm.outOfMemory();
            @memcpy(m.px, x.m.px);
            n.extra = m;
        }
        return Value.boolean(x.m.state == .ready);
    }
    /// A track that is off gives black pictures.
    pub fn dark(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const e = p.eyeOf(try whole(vm, a, 0, std.math.maxInt(u32))) orelse return Value.undef;
        e.dark = arg(a, 1).truthy();
        if (e.dark) {
            var i: usize = 0;
            while (i + 4 <= e.m.px.len) : (i += 4) e.m.px[i..][0..4].* = .{ 0, 0, 0, 255 };
            p.doc.soil(.paint);
        }
        return Value.undef;
    }
};
