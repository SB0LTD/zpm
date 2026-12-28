//! A recording taken apart: the files, the memory, and the way of a long
//! recording through the network in pieces that lie over each other.
//!
//!   piece -> waves.forward -> former.think -> each wave times its factor
//!         -> waves.backward -> faded in and out, added to the others
//!
//! Pieces of 8 seconds, as both models were trained with, or of another
//! length of `lengths`. Each begins half a piece after the one before, or a
//! sixth of one with more overlap: then every moment is the mean of six
//! looks at it instead of two, for three times the work. The fades are a
//! tenth of a piece, as in the programs the models' makers give (utils.py of
//! Kim's; modeling_bs_roformer.py).
//!
//! Only the piece at work is in memory, so a long recording takes as much of
//! it as a short one.
const std = @import("std");
const gen = @import("image_gen");
const hand = @import("../voices/hand.sig");
const pth = @import("../pth.sig");
pub const waves = @import("waves.sig");
pub const former = @import("former.sig");
const Device = gen.device.Device;
const Card = gen.device.Card;
const Pool = @import("task_pool").Pool;

pub const Error = former.Error;
pub const Model = former.Model;
pub const Part = former.Part;
pub const rate = 44_100;
/// Samples of a piece.
pub const whole_piece = 8 * rate;
/// Seconds of a piece. The network turns its rows by their place and has no
/// table of places, so it takes any length; 16 seconds are what
/// `former.max_tokens` has room for, and below 4 a voice has too little
/// around it.
pub const lengths = [_]usize{ 4, 6, 8, 12, 16 };
/// Two hours: a result of two channels is then 1.3 GB, of the 4 that a WAV
/// file can have.
pub const max_seconds = 7200;
/// How many pieces lie over each moment.
pub const usual_overlap = 2;
pub const more_overlap = 6;

/// `done` of `total` values while loading, or pieces.
pub const Watch = struct {
    context: *anyopaque,
    say: *const fn (*anyopaque, loading: bool, done: u64, total: u64) error{Cancelled}!void,
};
/// Gets the finished parts bit by bit: samples `from` on of `part`, left and
/// right, and what the recording itself has there. An error is kept for the
/// caller and ends the work.
pub const Taker = struct {
    context: *anyopaque,
    take: *const fn (*anyopaque, part: usize, from: usize, made: [2][]const f32, heard: [2][]const f32) error{Cancelled}!void,
};
/// A recording at `rate`. `read` gives samples `from` on of both ears, only
/// ones that exist, and mostly in their order.
pub const Recording = struct {
    context: *anyopaque,
    samples: usize,
    read: *const fn (*anyopaque, from: usize, out: [2][]f32) void,

    /// Samples `start` on, of which some may lie outside: there the sound is
    /// folded back at its ends, as `waves.folded` does it.
    fn piece(r: *const Recording, start: i64, out: [2][]f32) void {
        const last = r.samples - 1;
        var done: usize = 0;
        while (done < out[0].len) {
            const left = out[0].len - done;
            const at = @as(i64, @intCast(done)) + start;
            const k: usize = if (last == 0) 0 else @intCast(@mod(at, @as(i64, @intCast(2 * last))));
            // Forwards up to the last sample, then backwards to the second.
            const forwards = k <= last;
            const n: usize = @min(left, if (forwards) last - k + 1 else 2 * last - k);
            const from = if (forwards) k else 2 * last - k + 1 - n;
            const to: [2][]f32 = .{ out[0][done..][0..n], out[1][done..][0..n] };
            r.read(r.context, from, to);
            if (!forwards) for (to) |x| std.mem.reverse(f32, x);
            done += n;
        }
    }
};
/// One that is in memory.
pub const Held = struct {
    sound: [2][]const f32,

    pub fn recording(h: *Held) Recording {
        return .{ .context = h, .samples = h.sound[0].len, .read = &read };
    }
    fn read(raw: *anyopaque, from: usize, out: [2][]f32) void {
        const h: *Held = @ptrCast(@alignCast(raw));
        for (h.sound, out) |x, y| @memcpy(y, x[from..][0..y.len]);
    }
};

/// Pieces of a recording: the first begins before it, so that its beginning
/// too is looked at as often as the rest.
pub const Walk = struct {
    samples: usize,
    piece: usize,
    step: usize,

    pub fn of(samples: usize, piece: usize, overlap: usize) Walk {
        return .{ .samples = samples, .piece = piece, .step = piece / overlap };
    }
    pub fn count(w: Walk) usize {
        return (w.samples + (w.piece - w.step) + w.step - 1) / w.step;
    }
    pub fn start(w: Walk, number: usize) i64 {
        return @as(i64, @intCast(number * w.step)) - @as(i64, @intCast(w.piece - w.step));
    }
    /// How much a piece counts at its sample i.
    pub fn share(w: Walk, i: usize) f32 {
        const fade = w.piece / 10;
        const near = @min(i, w.piece - 1 - i);
        return if (near >= fade) 1 else @as(f32, @floatFromInt(near)) / @as(f32, @floatFromInt(fade - 1));
    }
};

pub const Separator = struct {
    model: Model = .voice,
    safe: hand.File = undefined,
    torch: pth.File = undefined,
    from: former.Source = undefined,
    bytes: []const u8 = &.{},
    device: Device = undefined,
    hand: hand.Hand = undefined,
    /// Memory for all of it on the device.
    whole: u64 = 0,
    former: former.Former = .{},
    /// Samples of a piece; set it before `need`, later with `fit`. Shorter
    /// ones than `lengths` make the check short.
    piece: usize = whole_piece,
    /// The memory was taken for pieces of so many samples.
    most: usize = 0,
    here: []align(4096) u8 = &.{},
    desk: Desk = undefined,

    /// Room on this side.
    const Desk = struct {
        sound: [2][]f32,
        made: [2][]f32,
        waves: []waves.Row,
        read: []f32,
        factors: []f32,
        even: []f32,
        shares: []f32,
        /// What the pieces so far add up to, from the piece at work on.
        sums: [4][2][]f32,
        weights: []f32,
        ready: [2][]f32,
    };

    /// Before all else. The bytes stay where they are while it is used.
    pub fn read(self: *Separator, model: Model, bytes: []const u8) Error!void {
        const c = former.Config.of(model);
        gen.weights.file_name = c.file;
        self.model = model;
        self.bytes = bytes;
        switch (model) {
            .voice => {
                self.torch.open(bytes) catch |err| return gen.weights.wrong("{t}", .{err});
                self.from = .{ .torch = &self.torch };
            },
            .four => {
                try self.safe.open(bytes);
                self.from = .{ .safe = &self.safe };
            },
        }
        waves.init();
    }
    pub fn need(self: *Separator, pool: *Pool, on_card: bool) Error!u64 {
        var dry: Device = .{ .pool = pool, .base = 4096, .size = 1 << 50 };
        dry.operand = if (on_card) .f16 else .f32;
        const h: hand.Hand = .{ .d = &dry, .s = undefined };
        var l: former.Loader = .{ .h = &h, .from = self.from, .count = true };
        try self.former.load(&l, self.model);
        return dry.used + self.former.work(waves.rowsOf(self.piece, self.former.c.hop), on_card);
    }
    /// Memory on this side; after `need`.
    pub fn needHere(self: *const Separator) usize {
        const n = self.piece;
        const rows = waves.rowsOf(n, self.former.c.hop);
        return 4 * (n * (2 + 2 + 1 + 1 + 1 + 2 + 2 * self.former.c.parts.len) + self.former.reads(rows) + self.former.gives(rows)) + rows * @sizeOf(waves.Row);
    }

    /// Takes the memory and brings the network there. `memory`: for work
    /// without a card. `here`: `needHere` bytes. After an error nothing stays.
    pub fn begin(self: *Separator, pool: *Pool, card: ?*Card, memory: []align(4096) u8, here: []align(4096) u8, watch: ?Watch, stop: @FieldType(Device, "stop")) Error!void {
        self.whole = try self.need(pool, card != null);
        self.most = self.piece;
        self.here = here;
        self.lay(here);
        self.device = if (card) |c| try Device.onCard(pool, c, self.whole) else .onProcessor(pool, memory);
        errdefer self.device.close();
        self.device.stop = stop;
        try self.hand.open(&self.device);
        errdefer self.hand.close();
        var tell: Loading = .{ .watch = watch, .total = self.bytes.len / 4 };
        var l: former.Loader = .{ .h = &self.hand, .from = self.from, .context = &tell, .say = &Loading.say };
        try self.former.load(&l, self.model);
        try self.device.breathe();
    }
    const Loading = struct {
        watch: ?Watch,
        total: u64,
        fn say(raw: *anyopaque, values: u64) error{Cancelled}!void {
            const t: *Loading = @ptrCast(@alignCast(raw));
            if (t.watch) |w| try w.say(w.context, true, @min(values, t.total), t.total);
        }
    };
    /// Another length of the pieces, after `begin`. False: they need more
    /// memory than was taken, and nothing has changed.
    pub fn fit(self: *Separator, piece: usize) bool {
        if (piece > self.most) return false;
        if (piece == self.piece) return true;
        self.piece = piece;
        self.lay(self.here);
        return true;
    }
    /// Before the card is closed.
    pub fn end(self: *Separator) void {
        self.hand.close();
        self.device.close();
    }
    fn lay(self: *Separator, here: []align(4096) u8) void {
        const c = self.former.c;
        const n = self.piece;
        const rows = waves.rowsOf(n, c.hop);
        const d = &self.desk;
        const first = rows * @sizeOf(waves.Row);
        d.waves = @as([*]waves.Row, @ptrCast(here.ptr))[0..rows];
        var rest: []f32 = @alignCast(std.mem.bytesAsSlice(f32, here[first .. here.len / 4 * 4]));
        const Cut = struct {
            fn of(all: *[]f32, size: usize) []f32 {
                defer all.* = all.*[size..];
                return all.*[0..size];
            }
        };
        d.sound = .{ Cut.of(&rest, n), Cut.of(&rest, n) };
        d.made = .{ Cut.of(&rest, n), Cut.of(&rest, n) };
        d.ready = .{ Cut.of(&rest, n), Cut.of(&rest, n) };
        d.even = Cut.of(&rest, n);
        d.shares = Cut.of(&rest, n);
        d.weights = Cut.of(&rest, n);
        for (d.sums[0..c.parts.len]) |*s| s.* = .{ Cut.of(&rest, n), Cut.of(&rest, n) };
        d.read = Cut.of(&rest, self.former.reads(rows));
        d.factors = Cut.of(&rest, self.former.gives(rows));
        waves.evener(rows, c.hop, d.even);
    }

    /// Takes the recording apart into `former.c.parts`, in that order.
    pub fn split(self: *Separator, recording: Recording, overlap: usize, watch: ?Watch, taker: Taker) Error!void {
        const n = self.piece;
        const d = &self.desk;
        const parts = self.former.c.parts.len;
        const w: Walk = .of(recording.samples, n, overlap);
        std.debug.assert(recording.samples != 0);
        for (d.shares, 0..) |*x, i| x.* = w.share(i);
        for (d.sums[0..parts]) |s| for (s) |x| @memset(x, 0);
        @memset(d.weights, 0);
        const all = w.count();
        for (0..all) |number| {
            const start = w.start(number);
            // What the piece before had of this one is read already.
            const old = if (number == 0) 0 else n - w.step;
            for (d.sound) |x| std.mem.copyForwards(f32, x[0..old], x[n - old ..]);
            recording.piece(start + @as(i64, @intCast(old)), .{ d.sound[0][old..], d.sound[1][old..] });
            try self.look();
            for (d.sums[0..parts], 0..) |s, part| {
                self.make(part);
                for (s, d.made) |to, from| for (to, from, d.shares) |*x, y, k| {
                    x.* += y * k;
                };
            }
            for (d.weights, d.shares) |*x, k| x.* += k;
            // No later piece touches the first `step` samples any more.
            const from: usize = @intCast(@max(0, -start));
            const to: usize = @intCast(@min(@as(i64, @intCast(w.step)), @as(i64, @intCast(w.samples)) - start));
            if (from < to) for (d.sums[0..parts], 0..) |s, part| {
                for (s, d.ready) |x, y| for (x[from..to], d.weights[from..to], y[from..to]) |a, k, *b| {
                    b.* = if (k > 1e-8) a / k else 0;
                };
                const place: usize = @intCast(start + @as(i64, @intCast(from)));
                try taker.take(taker.context, part, place, .{ d.ready[0][from..to], d.ready[1][from..to] }, .{ d.sound[0][from..to], d.sound[1][from..to] });
            };
            for (d.sums[0..parts]) |s| for (s) |x| move(x, w.step);
            move(d.weights, w.step);
            if (watch) |t| try t.say(t.context, false, number + 1, all);
        }
    }
    fn move(x: []f32, step: usize) void {
        std.mem.copyForwards(f32, x[0 .. x.len - step], x[step..]);
        @memset(x[x.len - step ..], 0);
    }

    /// From `desk.sound` to the factors of all its waves.
    pub fn look(self: *Separator) Error!void {
        const d = &self.desk;
        waves.forward(self.device.pool, .{ d.sound[0], d.sound[1] }, self.former.c.hop, d.waves);
        self.former.prepare(self.device.pool, d.waves, d.read);
        try self.former.think(&self.hand, d.waves.len, d.read, null, d.factors);
    }
    /// A part of the piece, from `look`'s factors to `desk.made`.
    pub fn make(self: *Separator, part: usize) void {
        const d = &self.desk;
        const source: Masked = .{ .s = self, .part = part };
        waves.backward(self.device.pool, source, d.waves.len, self.former.c.hop, d.even, d.made);
    }
    const Masked = struct {
        s: *const Separator,
        part: usize,
        /// Each wave times its factor; of several bands their mean.
        pub fn row(m: Masked, t: usize, out: *waves.Row) void {
            const f = &m.s.former;
            const d = &m.s.desk;
            var factor: waves.Row = @splat(@splat(0));
            var bands: [waves.bins]f32 = @splat(0);
            for (f.bands.slice()) |b| {
                const x = d.factors[f.place(b, d.waves.len, t, m.part)..][0..b.values()];
                for (factor[b.first..][0..b.count], bands[b.first..][0..b.count], 0..) |*y, *n, i| {
                    for (y, x[4 * i ..][0..4]) |*to, v| to.* += v;
                    n.* += 1;
                }
            }
            for (out, &factor, bands, &d.waves[t]) |*o, *k, n, *v| {
                inline for (.{ 0, 2 }) |ear| {
                    o[ear] = (v[ear] * k[ear] - v[ear + 1] * k[ear + 1]) / n;
                    o[ear + 1] = (v[ear] * k[ear + 1] + v[ear + 1] * k[ear]) / n;
                }
            }
        }
    };
};

// ── Tests ───────────────────────────────────────────────────────────────────

test "stems: every sample is in enough pieces and comes out once" {
    const t = std.testing;
    for ([_]usize{ 1, 99, 100, 101, 999, 1000, 12_345 }) |samples| for ([_]usize{ usual_overlap, more_overlap }) |overlap| {
        const w: Walk = .of(samples, 600, overlap);
        var next: i64 = 0;
        for (0..w.count()) |number| {
            const from = @max(0, w.start(number));
            const to = @min(@as(i64, @intCast(samples)), w.start(number) + @as(i64, @intCast(w.step)));
            if (from >= to) continue;
            try t.expectEqual(next, from);
            next = to;
        }
        try t.expectEqual(@as(i64, @intCast(samples)), next);
        // The pieces' shares at the first sample and at one in the middle.
        for ([_]usize{ 0, samples / 2, samples - 1 }) |at| {
            var sum: f32 = 0;
            for (0..w.count()) |number| {
                const i = @as(i64, @intCast(at)) - w.start(number);
                if (i >= 0 and i < w.piece) sum += w.share(@intCast(i));
            }
            try t.expect(sum > 0.9);
        }
    };
    const w: Walk = .of(10_000, 600, 2);
    try t.expectEqual(@as(f32, 0), w.share(0));
    try t.expectEqual(@as(f32, 0), w.share(599));
    try t.expectEqual(@as(f32, 1), w.share(60));
    // Four minutes: 61 pieces of 8 seconds, and three times as many.
    try t.expectEqual(@as(usize, 61), Walk.of(240 * rate, whole_piece, usual_overlap).count());
    try t.expectEqual(@as(usize, 185), Walk.of(240 * rate, whole_piece, more_overlap).count());
}

test "stems: a piece is read as if the recording were folded at its ends" {
    const t = std.testing;
    const S = struct {
        var sound: [2][50]f32 = undefined;
        var out: [2][130]f32 = undefined;
    };
    for (&S.sound, 0..) |*x, ear| for (x, 0..) |*v, i| {
        v.* = @floatFromInt(100 * ear + i);
    };
    for ([_]usize{ 1, 2, 7, 50 }) |samples| for ([_]i64{ -120, -49, -1, 0, 3, 48, 200 }) |start| {
        var held: Held = .{ .sound = .{ S.sound[0][0..samples], S.sound[1][0..samples] } };
        held.recording().piece(start, .{ &S.out[0], &S.out[1] });
        for (S.out, S.sound) |got, from| for (got, 0..) |v, i| {
            try t.expectEqual(from[waves.folded(start + @as(i64, @intCast(i)), samples)], v);
        };
    };
}
test "stems: the lengths go into the network, and fade" {
    const t = std.testing;
    for (lengths) |seconds| for ([_]usize{ usual_overlap, more_overlap }) |overlap| {
        const w: Walk = .of(100 * rate, seconds * rate, overlap);
        try t.expect(w.step * overlap == w.piece and w.piece % 10 == 0);
        for (std.enums.values(Model)) |m| {
            const c = former.Config.of(m);
            try t.expect(waves.rowsOf(w.piece, c.hop) + c.extra <= former.max_tokens);
        }
    };
    try t.expect(std.mem.indexOfScalar(usize, &lengths, whole_piece / rate) != null);
}
