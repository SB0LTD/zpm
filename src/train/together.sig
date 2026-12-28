//! Several runs that learn at once: each has an adapter, rows and a pace of
//! its own, and the model lies in memory only once. In a pass their lines
//! stand behind each other, and each adapter sees only its own tokens, so it
//! learns what it learns alone.
//!
//! One run more, `base`, has the model, the card and the lines of all. Runs
//! that do not go together, or do not fit, go one after the other.
const std = @import("std");
const load = @import("load.sig");
const model = @import("model.sig");
const rows = @import("rows.sig");
const run_parts = @import("run_parts.sig");
const runs = @import("run.sig");
const Pool = @import("task_pool").Pool;
const Watch = @import("watch.sig").Watch;
const Run = runs.Run;
const Crew = model.Crew;
const Studio = run_parts.Studio;
const Wish = run_parts.Wish;
const Error = run_parts.Error;

pub const most = 8;

/// Why such a run learns only alone; null: it can learn beside others.
fn unfit(s: *const runs.Settings) ?[]const u8 {
    const a = s.want.adapter orelse return "one of them trains the whole model";
    if (s.adapter.len > 0) return "one of them goes on with an adapter";
    if ((s.form != .chat and s.form != .instruction and s.form != .text) or s.prefer != null or s.grpo != null or s.pictures) return "one of them learns in another way than from texts";
    if (s.practise != null or s.draft != null) return "one of them practises a small format or has a drafter";
    if (a.kind != .lora or a.table or a.out or a.parts.count() > 0) return "one of them has another kind of adapter than LoRA, or teaches the word table";
    if (s.dropout > 0 or s.noise > 0 or s.smoothing > 0) return "one of them has dropout, noise on words or label smoothing";
    if (s.max_gradient_value > 0 or s.max_gradient_leaf > 0) return "one of them limits single numbers or matrices of the gradient";
    if (s.evaluate_every > 0 or s.event_files) return "one of them is evaluated or writes event files";
    if (s.states_away == .yes or s.offload == .count) return "one of them keeps parts in RAM";
    return null;
}
/// Why two runs do not go together.
fn unlike(a: *const runs.Settings, b: *const runs.Settings) ?[]const u8 {
    if (!std.mem.eql(u8, a.folder, b.folder)) return "they have different models";
    if ((a.want.small orelse .f16) != (b.want.small orelse .f16)) return "they hold the model in different numbers of bits";
    if (a.kind != b.kind) return "they have different optimizers";
    if (!a.want.adapter.?.modules.eql(b.want.adapter.?.modules)) return "they teach different layers";
    return null;
}

pub const Together = struct {
    studio: Studio,
    /// What the studio wants of one run, or of all.
    ask_one: *const fn (*anyopaque, which: usize) Wish,
    pool: *Pool,
    where: run_parts.Where,
    kept: *runs.Kept,

    base: Run,
    members: [most]Run,
    voices: [most]Voice,
    folders: [most][]const u8,
    /// Those that have not ended.
    open: [most]bool,
    /// The last checkpoint of each that this process wrote.
    saved: [most]?u64,
    n: usize,
    failed: bool,
    /// Why they go one after the other.
    reason: []const u8,
    text: [(256 << 10) + 32]u8,

    // By their place among the adapters. `who`: the run.
    who: [most]usize,
    count: usize,
    crew: Crew,
    shares: [most]model.Share,
    rooms: [most]rows.Room,
    courses: [most]Run.Course,
    watches: [most]Watch,
    /// The line of all.
    all: rows.Room,
    tokens: usize,
    parts: usize,

    /// The lines of one run say which it is.
    const Voice = struct {
        t: *Together,
        which: usize,

        fn studio(v: *Voice) Studio {
            return .{ .context = v, .say = say, .ask = ask, .now = now, .judged = judged, .rest = rest };
        }
        fn of(raw: *anyopaque) *Voice {
            return @ptrCast(@alignCast(raw));
        }
        fn say(raw: *anyopaque, line: []const u8) void {
            const v = of(raw);
            const up = &v.t.studio;
            up.say(up.context, std.fmt.bufPrint(&v.t.text, "{{\"run\":{d},{s}", .{ v.which, line[1..] }) catch return);
        }
        fn ask(raw: *anyopaque) Wish {
            const v = of(raw);
            return v.t.ask_one(v.t.studio.context, v.which);
        }
        fn now(raw: *anyopaque) u64 {
            const up = &of(raw).t.studio;
            return up.now(up.context);
        }
        fn judged(raw: *anyopaque, id: u64) ?f64 {
            const up = &of(raw).t.studio;
            return up.judged(up.context, id);
        }
        fn rest(raw: *anyopaque) void {
            const up = &of(raw).t.studio;
            up.rest(up.context);
        }
    };

    /// `t` may be undefined before. False: one of the runs failed.
    pub fn go(t: *Together, studio: Studio, ask_one: *const fn (*anyopaque, usize) Wish, pool: *Pool, where: run_parts.Where, kept: *runs.Kept, folders: []const []const u8) bool {
        t.studio = studio;
        t.ask_one = ask_one;
        t.pool = pool;
        t.where = where;
        t.kept = kept;
        t.n = folders.len;
        t.failed = false;
        t.reason = "";
        for (folders, 0..) |folder, k| {
            t.folders[k] = folder;
            t.voices[k] = .{ .t = t, .which = k };
            t.open[k] = true;
            t.saved[k] = null;
            const r = &t.members[k];
            r.* = .{ .studio = t.voices[k].studio(), .pool = pool, .folder = folder, .where = where };
            r.wake();
        }
        const b = &t.base;
        b.* = .{ .studio = studio, .pool = pool, .folder = "", .where = where, .kept = kept };
        b.wake();
        t.learn() catch |e| switch (e) {
            error.Apart => {},
            error.CardFull, error.CardFailed, error.NotEnoughMemory => t.reason = if (b.why.len > 0) b.why else runs.explain(@errorCast(e)),
            // It would be the same for each alone.
            else => for (0..t.n) |k| if (t.open[k]) {
                if (t.members[k].why.len == 0) t.members[k].why = b.why;
                t.fail(k, @errorCast(e));
            },
        };
        if (t.reason.len > 0) b.log("info", "The runs go one after the other: {s}", .{t.reason});
        for (0..t.n) |k| if (t.open[k]) t.leave(k);
        b.shut();
        b.memory.close();
        for (0..t.n) |k| if (t.open[k]) t.alone(k);
        return !t.failed;
    }
    fn alone(t: *Together, k: usize) void {
        const b = &t.base;
        b.* = .{ .studio = t.voices[k].studio(), .pool = t.pool, .folder = t.folders[k], .where = t.where, .kept = t.kept };
        if (b.look() != .go_on) return b.bye();
        b.go(t.saved[k]) catch |e| {
            t.failed = true;
            var line: [4096]u8 = undefined;
            b.studio.say(b.studio.context, run_parts.complaint(&line, e, b.why, null));
        };
        b.memory.close();
    }
    /// Gives back what a run has of its own. The model is the base's.
    fn leave(t: *Together, k: usize) void {
        const r = &t.members[k];
        r.loaded = .{};
        r.on_card = false;
        r.shut();
        r.memory.close();
    }
    fn close(t: *Together, k: usize) void {
        t.leave(k);
        t.open[k] = false;
    }
    fn fail(t: *Together, k: usize, e: Error) void {
        const r = &t.members[k];
        var line: [4096]u8 = undefined;
        const said = run_parts.complaint(&line, e, r.why, null);
        t.failed = true;
        // Its words come before the last line.
        t.close(k);
        r.studio.say(r.studio.context, said);
    }
    fn apart(t: *Together, why: []const u8) error{Apart} {
        t.reason = why;
        return error.Apart;
    }
    fn left(t: *const Together) usize {
        return std.mem.count(bool, t.open[0..t.n], &.{true});
    }
    /// What went wrong ends only this run. False: it ends the work of all.
    fn onlyIts(e: Error) bool {
        return switch (e) {
            error.CardFull, error.CardFailed, error.NotEnoughMemory, error.Stopped => false,
            else => true,
        };
    }
    /// The end of a run, as its people or its steps want it.
    fn end(t: *Together, k: usize) Error!void {
        const r = &t.members[k];
        if (r.look() == .stop) r.bye() else r.finish(t.saved[k]) catch |e| {
            if (!onlyIts(e)) return t.blame(r, e);
            return t.fail(k, e);
        };
        t.close(k);
    }
    /// The studio wants all to end.
    fn endAll(t: *Together) Error!void {
        for (0..t.n) |k| if (t.open[k]) try t.end(k);
    }
    /// The card is the base's: it knows what the matter is.
    fn blame(t: *Together, r: *Run, e: Error) Error {
        r.why = "";
        if (e == error.CardFull or e == error.CardFailed) t.base.why = t.base.card.trouble();
        return e;
    }

    fn learn(t: *Together) (Error || error{Apart})!void {
        const b = &t.base;
        b.phase("starting", "Reading the settings");
        t.count = 0;
        for (0..t.n) |k| {
            t.members[k].settings() catch |e| {
                t.fail(k, e);
                continue;
            };
            t.who[t.count] = k;
            t.count += 1;
        }
        if (t.left() < 2) return error.Apart;
        const who = t.who[0..t.count];
        const first = &t.members[who[0]];
        for (who) |k| if (unfit(&t.members[k].s) orelse unlike(&first.s, &t.members[k].s)) |why| return t.apart(why);

        b.phase("loading_model", "Reading the weights");
        b.s = first.s;
        const s = &b.s;
        const folder = try b.memory.take(u8, first.s.folder.len);
        @memcpy(folder, first.s.folder);
        s.folder = folder;
        s.want.adapters = who.len;
        s.states_away = .no;
        s.offload = .off;
        if (s.recompute == .ram) s.recompute = .on;
        for (who) |k| {
            const budget = t.members[k].s.budget;
            if (budget > 0) s.budget = if (s.budget == 0) budget else @min(s.budget, budget);
        }
        b.loaded.open(&b.memory, t.pool, s.folder, s.want) catch |e| {
            if (e != error.NotEnoughMemory) b.why = b.loaded.why;
            return e;
        };
        try b.fits();
        const each = b.loaded.count;
        if (each == 0) return error.NothingToTrain;
        for (who[1..]) |k| {
            const x = &t.members[k].s;
            try b.loaded.another(x.want.adapter.?.rank, x.seed);
        }
        b.phase("loading_data", "Turning the rows into tokens");
        for (who) |k| {
            const r = &t.members[k];
            r.loaded = b.loaded;
            r.s.want.adapter.?.modules = b.loaded.want.adapter.?.modules;
            r.s.context = @min(r.s.context, b.loaded.config.context);
            r.data() catch |e| {
                if (e == error.NotEnoughMemory) return e;
                t.fail(k, e);
                continue;
            };
            if (b.look() != .go_on) return t.endAll();
        }
        if (t.left() < 2) return error.Apart;

        b.phase("preparing", "Making room for the training");
        var longest: [most]usize = @splat(0);
        var total: usize = 0;
        for (who, 0..) |k, i| if (t.open[k]) {
            const r = &t.members[k];
            longest[i] = @max(r.learn.longest, r.joinedTo(r.learn.longest));
            total += std.mem.alignForward(usize, longest[i], Crew.step);
        };
        const ones = try b.memory.take(Crew.One, who.len);
        for (ones, who) |*o, k| {
            const a = &t.members[k].s.want.adapter.?;
            o.* = .{ .rank = a.rank, .scale = a.scale() };
        }
        const m = &b.loaded.model;
        m.rank = Crew.settle(ones);
        t.crew = .{ .ones = ones, .each = @intCast(each), .losses = try b.memory.take(f64, who.len) };
        m.crew = &t.crew;
        m.stop = .{ .context = b, .ask = Run.enough };
        b.most = total;
        const why = b.toCard(total) catch |e| {
            if (b.no_room) return t.apart(if (b.why.len > 0) b.why else b.card.trouble());
            return if (e == error.Stopped) t.endAll() else if (e == error.Refused) error.Refused else b.blame(@errorCast(e));
        };
        if (b.no_room) return t.apart(why);
        if (!b.on_card) {
            b.loaded.here() catch |e| {
                b.why = b.loaded.why;
                return e;
            };
            try m.prepare(&b.memory, total, s.recompute, true, false);
        }
        t.all = .{ .tokens = try b.memory.take(u32, total), .targets = try b.memory.take(i32, total), .segments = try b.memory.take(model.Segment, who.len * (rows.most_joined + 1)), .rows = &.{} };
        for (who, 0..) |k, i| if (t.open[k]) try t.ready(k, i, each, longest[i]);
        if (b.on_card) {
            b.engine.join() catch |e| return b.blame(e);
            b.log("info", "{d} adapters learn together on the {s}, with {d} MB of its memory and {d} MB of RAM", .{ t.left(), b.card.name, b.engine.d.used >> 20, b.memory.used >> 20 });
        } else b.log("info", "{d} adapters learn together on the processor ({s}), with {d} MB of memory", .{ t.left(), why, b.memory.used >> 20 });
        b.phase("training", "");
        while (t.left() > 0) t.step() catch |e| {
            if (e != error.Stopped) return e;
            // What is saved is the last whole step.
            return t.endAll();
        };
        if (b.look() == .go_on) b.keepCard();
    }
    /// A run sees its own adapter as if there were no others.
    fn ready(t: *Together, k: usize, i: usize, each: usize, longest: usize) Error!void {
        const b = &t.base;
        const r = &t.members[k];
        r.loaded = b.loaded;
        const own = &r.loaded.model;
        own.params = b.loaded.model.params[i * each ..][0..each];
        own.rank = t.crew.ones[i].rank;
        own.crew = null;
        r.on_card = b.on_card;
        if (b.on_card) {
            const e = &r.engine;
            e.* = b.engine;
            r.cards.alone(e, &b.card);
            e.m = own;
            e.params = b.engine.params[i * each ..][0..each];
            e.gradients = e.params[0].g;
            e.gradient_bytes = 0;
            for (own.params) |*p| e.gradient_bytes += std.mem.alignForward(usize, p.w.len * 4, 256);
        }
        const numbers = try r.memories();
        t.rooms[i] = try rows.Room.init(&r.memory, longest);
        t.courses[i] = try r.course(r.joinedTo(r.learn.longest), r.s.lines);
        t.watches[i] = .{};
        try r.gather();
        if (b.on_card) r.engine.push(r.states) catch |e| return t.blame(r, r.blame(e));
        r.log("info", "{d} numbers learn", .{numbers});
        r.say("{{\"type\":\"begin\",\"step\":0,\"total\":{d}}}", .{t.courses[i].total});
    }

    /// Puts a run's line behind the others.
    fn add(t: *Together, line: *const model.Line, i: usize) void {
        const all = &t.all;
        const from = std.mem.alignForward(usize, t.tokens, Crew.step);
        if (from > t.tokens) {
            // Nobody learns from what is between two lines.
            @memset(all.tokens[t.tokens..from], 0);
            @memset(all.targets[t.tokens..from], -1);
            all.segments[t.parts] = .{ .start = @intCast(t.tokens), .end = @intCast(from) };
            t.parts += 1;
        }
        const n = line.tokens.len;
        @memcpy(all.tokens[from..][0..n], line.tokens);
        @memcpy(all.targets[from..][0..n], line.targets);
        for (line.segments, all.segments[t.parts..][0..line.segments.len]) |seg, *o| o.* = .{ .start = @intCast(from + seg.start), .end = @intCast(from + seg.end) };
        t.parts += line.segments.len;
        t.tokens = from + n;
        t.shares[t.crew.shares.len] = .{ .start = @intCast(from), .end = @intCast(from + n), .who = @intCast(i) };
        t.crew.shares = t.shares[0 .. t.crew.shares.len + 1];
    }
    /// A step of every run that still learns: first all lines, then what each
    /// learns from them. A run with fewer lines or steps is done sooner.
    fn step(t: *Together) Error!void {
        const b = &t.base;
        const m = &b.loaded.model;
        const who = t.who[0..t.count];
        const began = t.studio.now(t.studio.context);
        if (b.on_card) b.engine.forget() catch |e| return b.blame(e) else for (m.params) |*p| @memset(p.g, 0);
        var loss: [most]f64 = @splat(0);
        var learned: [most]u64 = @splat(0);
        var tokens: [most]u64 = @splat(0);
        var pass: u64 = 0;
        while (true) : (pass += 1) {
            if (b.look() == .stop) return error.Stopped;
            t.tokens = 0;
            t.parts = 0;
            t.crew.shares = &.{};
            for (who, 0..) |k, i| if (t.open[k] and pass < t.members[k].s.lines) {
                const line = t.courses[i].stream.next(&t.rooms[i]) orelse continue;
                t.add(&line, i);
                tokens[i] += line.tokens.len;
                for (line.targets) |x| learned[i] += @intFromBool(x >= 0);
            };
            if (t.crew.shares.len == 0) break;
            const line: model.Line = .{ .tokens = t.all.tokens[0..t.tokens], .segments = t.all.segments[0..t.parts], .targets = t.all.targets[0..t.tokens] };
            const how: model.Learn = .{ .scale = 1 };
            _ = (if (b.on_card) b.engine.train(&line, &how) else m.train(&line, &how)) catch |e| return b.blame(e);
            for (t.crew.shares) |*x| loss[x.who] += t.crew.losses[x.who];
        }
        for (who, 0..) |k, i| if (t.open[k]) {
            const r = &t.members[k];
            const at = &t.courses[i];
            _ = r.learnFrom(&t.watches[i], .{ .loss = loss[i], .words = learned[i], .tokens = tokens[i], .began = began, .total = at.total, .given = at.stream.given }) catch |e| {
                if (!onlyIts(e)) return t.blame(r, e);
                t.fail(k, e);
                continue;
            };
            t.after(k, at.total) catch |e| {
                if (!onlyIts(e)) return t.blame(r, e);
                t.fail(k, e);
            };
        };
        if (b.on_card and t.left() > 0) b.engine.join() catch |e| return b.blame(e);
    }
    /// Between two steps of a run.
    fn after(t: *Together, k: usize, total: u64) Error!void {
        const r = &t.members[k];
        if (r.saver.ready()) try r.settle();
        if (r.look() != .go_on) return t.end(k);
        if (r.s.save_every > 0 and r.head.step % r.s.save_every == 0) {
            try r.save(r.s.aside);
            t.saved[k] = r.head.step;
            r.phase("training", "");
        }
        if (r.head.step >= total) return t.end(k);
    }
};

test "together: which runs go together" {
    const t = std.testing;
    const lora: load.Adapter = .{ .rank = 16, .alpha = 32 };
    const a: runs.Settings = .{ .folder = "m", .want = .{ .adapter = lora, .small = .q4_0 } };
    try t.expect(unfit(&a) == null and unlike(&a, &a) == null);
    // Rank, strength, rows, rate, seed and length may differ.
    var b = a;
    b.want.adapter = .{ .rank = 8, .alpha = 8, .root = true };
    b.rate = 1e-3;
    b.seed = 5;
    b.steps = 9;
    b.context = 512;
    b.form = .text;
    try t.expect(unfit(&b) == null and unlike(&a, &b) == null);
    inline for (.{ .{ "dropout", 0.1 }, .{ "smoothing", 0.1 }, .{ "noise", 5 }, .{ "max_gradient_value", 1 }, .{ "max_gradient_leaf", 1 }, .{ "evaluate_every", 0.5 }, .{ "event_files", true }, .{ "form", .pairs }, .{ "form", .decision }, .{ "adapter", "x" }, .{ "practise", .q4_0 }, .{ "states_away", .yes }, .{ "offload", .count }, .{ "pictures", true } }) |x| {
        var c = a;
        @field(c, x[0]) = x[1];
        try t.expect(unfit(&c) != null);
    }
    for ([_]?load.Adapter{ null, .{ .rank = 4, .alpha = 4, .kind = .dora }, .{ .rank = 4, .alpha = 4, .table = true } }) |x| {
        var c = a;
        c.want.adapter = x;
        try t.expect(unfit(&c) != null);
    }
    b.want.small = null;
    try t.expect(unlike(&a, &b) != null);
    b = a;
    b.folder = "n";
    try t.expect(unlike(&a, &b) != null);
    b = a;
    b.kind = .muon;
    try t.expect(unlike(&a, &b) != null);
    b = a;
    b.want.adapter.?.modules = .initMany(&.{.q_proj});
    try t.expect(unlike(&a, &b) != null);
}
test "together: a line of one run says whose it is" {
    const S = struct {
        var t: Together = undefined;
        var got: [100]u8 = undefined;
        var n: usize = 0;
        fn say(_: *anyopaque, line: []const u8) void {
            n = line.len;
            @memcpy(got[0..n], line);
        }
        fn askAll(_: *anyopaque) Wish {
            return .go_on;
        }
        fn askOne(_: *anyopaque, which: usize) Wish {
            return if (which == 2) .stop else .go_on;
        }
        fn now(_: *anyopaque) u64 {
            return 7;
        }
        fn judged(_: *anyopaque, _: u64) ?f64 {
            return null;
        }
        fn rest(_: *anyopaque) void {}
    };
    S.t.studio = .{ .context = &S.n, .say = S.say, .ask = S.askAll, .now = S.now, .judged = S.judged, .rest = S.rest };
    S.t.ask_one = S.askOne;
    S.t.voices[2] = .{ .t = &S.t, .which = 2 };
    const v = S.t.voices[2].studio();
    v.say(v.context, "{\"type\":\"ready\"}");
    try std.testing.expectEqualStrings("{\"run\":2,\"type\":\"ready\"}", S.got[0..S.n]);
    try std.testing.expect(v.ask(v.context) == .stop and v.now(v.context) == 7);
}
