//! A worker: a second page that nobody sees and that only runs scripts, on a
//! thread of its own or, where the app gives none, a step at a time. The two
//! share no objects. What they say to each other is copied into notes; what
//! the worker wants of the outside its page asks for.
const std = @import("std");
const js = @import("js");
const page = @import("page.sig");
const text = @import("text.sig");
const Arena = js.heap.Arena;
const Region = js.heap.Region;
const Oom = error{OutOfMemory};

/// A message between scripts: `words` is the JSON that web.js makes, `bins`
/// the bytes it points to. `port` 0: to the worker or its page itself.
///
/// Between a page and one inside of it: only a page of the origin `target`
/// gets it ("*": any; "/": the sender's); `origin` is the sender's.
pub const Said = struct { port: u32, words: []const u8, bins: []const []const u8, target: []const u8 = "", origin: []const u8 = "" };
pub const Failure = struct { words: []const u8, file: []const u8, line: u32, col: u32 };
/// To the worker.
pub const Down = union(enum) {
    answer: page.Page.Answer,
    part: struct { id: u32, part: page.Part },
    socket: struct { id: u32, news: page.SocketNews },
    said: Said,
};
/// From the worker.
pub const Up = union(enum) {
    ask: page.Request,
    drop: u32,
    socket: page.SocketCall,
    said: Said,
    failed: Failure,
    closed,
};
/// What the one who gives threads is told.
pub const Call = union(enum) {
    /// A thread shall call `run` of this worker; false: there is none.
    begin,
    /// Ends its rest.
    wake,
    /// Said on its thread: it has nothing to do for so many milliseconds.
    rest: f64,
    /// Waits for the thread to end; false: it does not.
    end,
};

/// Notes that one thread puts in and another takes out.
pub fn Box(comptime T: type) type {
    return struct {
        lock: @import("sound.sig").Lock = .{},
        rooms: [2]Arena = .{ .{}, .{} },
        first: [2]?*Note = .{ null, null },
        last: ?*Note = null,
        in: u1 = 0,

        const Self = @This();
        const Note = struct { note: T, next: ?*Note = null };
        const room = 1 << 30;

        pub fn init(b: *Self) Oom!void {
            for (&b.rooms) |*r| r.region = try Region.reserve(room);
        }
        pub fn deinit(b: *Self) void {
            for (&b.rooms) |*r| r.region.release();
        }
        pub fn put(b: *Self, note: T) Oom!void {
            b.lock.take();
            defer b.lock.give();
            const a = &b.rooms[b.in];
            const n = &(try a.alloc(Note, 1))[0];
            n.* = .{ .note = try dupe(a, note) };
            if (b.last) |l| l.next = n else b.first[b.in] = n;
            b.last = n;
        }
        pub fn any(b: *Self) bool {
            b.lock.take();
            defer b.lock.give();
            return b.first[b.in] != null;
        }
        /// All that came; good until the next call.
        pub fn take(b: *Self) ?*Note {
            b.lock.take();
            defer b.lock.give();
            const o = b.in;
            b.in ^= 1;
            const a = &b.rooms[b.in];
            a.reset();
            // Memory of something large is given back.
            if (a.region.committed > 32 << 20) {
                a.region.release();
                a.region = Region.reserve(room) catch .{};
            }
            b.first[b.in] = null;
            b.last = null;
            return b.first[o];
        }
    };
}
/// The same with all its texts in `a`.
fn dupe(a: *Arena, x: anytype) Oom!@TypeOf(x) {
    const T = @TypeOf(x);
    if (T == []const u8) return a.dupe(x);
    if (T == []const []const u8) {
        const l = try a.alloc([]const u8, x.len);
        for (x, l) |s, *d| d.* = try a.dupe(s);
        return l;
    }
    switch (@typeInfo(T)) {
        .@"struct" => |s| {
            var o = x;
            inline for (s.field_names) |f| @field(o, f) = try dupe(a, @field(x, f));
            return o;
        },
        .@"union" => switch (x) {
            inline else => |y, tag| return @unionInit(T, @tagName(tag), try dupe(a, y)),
        },
        else => return x,
    }
}

pub const Worker = struct {
    id: u32,
    boss: *page.Page,
    /// Where the page itself turns.
    host: page.Outside,
    url: []const u8 = "",
    name: []const u8 = "",
    /// Of its page: the origin, and whether that came in a safe way.
    site: []const u8 = "",
    safe: bool = false,
    module: bool,
    opt: page.Options,
    fonts: [48]text.Font = undefined,
    n_fonts: usize = 0,
    /// Of this struct and its names.
    mem: Arena = .{},
    in: Box(Down) = .{},
    out: Box(Up) = .{},
    /// It has a thread. The two handles belong to the one who gave it.
    alone: bool = false,
    thread: ?*anyopaque = null,
    bell: ?*anyopaque = null,
    /// Its page has no more use for it.
    ending: std.atomic.Value(bool) = .init(false),
    /// It is done by itself.
    over: std.atomic.Value(bool) = .init(false),
    /// Without a thread: when it wants to go on.
    due: f64 = 0,

    // Its own side
    page: page.Page = undefined,
    made: bool = false,
    leaving: bool = false,
    /// (notes may have come while a script waited)
    again: bool = false,
    /// Messages that came before its script had run.
    held: js.heap.List(Said) = .{},

    // ── Of its page ─────────────────────────────────────────────────────────

    pub fn make(boss: *page.Page, id: u32, url: []const u8, module: bool, name: []const u8) Oom!*Worker {
        var mem = Arena{ .region = try Region.reserve(@sizeOf(Worker) + url.len + name.len + boss.site.len + (64 << 10)) };
        errdefer mem.region.release();
        const w = &(try mem.alloc(Worker, 1))[0];
        w.* = .{ .id = id, .boss = boss, .host = boss.out, .module = module, .opt = boss.opt };
        w.url = try mem.dupe(url);
        w.name = try mem.dupe(name);
        w.site = try mem.dupe(boss.site);
        w.safe = boss.isSafe();
        w.opt.memory = @max(boss.opt.memory / 4, 64 << 20);
        w.opt.script_ms = std.math.inf(f64);
        for (boss.text.fonts[0..@min(boss.own_fonts, w.fonts.len)]) |f| {
            w.fonts[w.n_fonts] = .{ .family = f.family, .weight = f.weight, .italic = f.italic, .index = f.index, .bytes = f.bytes, .role = f.role };
            w.n_fonts += 1;
        }
        errdefer {
            w.in.deinit();
            w.out.deinit();
        }
        try w.in.init();
        try w.out.init();
        w.mem = mem;
        return w;
    }
    pub fn tell(w: *Worker, note: Down) void {
        w.due = 0;
        w.in.put(note) catch {
            w.host.console(w.host.ctx, .@"error", "A worker is so far behind that a message to it was lost.");
            return;
        };
        if (w.alone) _ = w.host.worker.?(w.host.ctx, w, .wake);
    }
    /// Ends it, whatever it does, and gives its memory back.
    pub fn end(w: *Worker) void {
        w.ending.store(true, .release);
        // (one that does not stop keeps its memory)
        if (w.alone and !w.host.worker.?(w.host.ctx, w, .end)) return;
        if (w.made) w.page.deinit();
        w.in.deinit();
        w.out.deinit();
        var r = w.mem.region;
        r.release();
    }

    // ── On its thread ───────────────────────────────────────────────────────

    pub fn run(w: *Worker) void {
        while (!w.ending.load(.acquire) and !w.over.load(.acquire)) {
            const ms = w.turn();
            if (ms > 0 and !w.over.load(.acquire)) _ = w.host.worker.?(w.host.ctx, w, .{ .rest = ms });
        }
    }
    /// Does what can be done now; how long it may rest then.
    pub fn turn(w: *Worker) f64 {
        const p = &w.page;
        if (!w.made) w.begin() catch |e| {
            w.say(.{ .failed = .{ .words = if (e == error.OutOfMemory) "The worker has no memory to start with." else "The worker could not be started.", .file = w.url, .line = 0, .col = 0 } });
            return w.finish();
        };
        var it = w.in.take();
        while (it) |n| : (it = n.next) switch (n.note) {
            .answer => |a| p.answer(a),
            .part => |x| p.answerPart(x.id, x.part),
            .socket => |x| p.socketNews(x.id, x.news),
            .said => |m| if (p.loaded) p.letter(0, m) else {
                _ = w.held.add(&p.mem, dupe(&p.mem, m) catch continue) catch continue;
            },
        };
        var more = true;
        var k: u32 = 0;
        while (more and k < 20 and !w.ending.load(.acquire)) : (k += 1) more = p.step();
        if (p.loaded and w.held.n > 0) {
            for (w.held.slice()) |m| p.letter(0, m);
            w.held.n = 0;
            more = true;
        }
        if (p.dead or w.leaving) return w.finish();
        if (w.again) {
            w.again = false;
            return 0;
        }
        return if (more) 0 else p.wait() orelse 60000;
    }
    fn finish(w: *Worker) f64 {
        w.over.store(true, .release);
        w.say(.closed);
        return 0;
    }
    fn begin(w: *Worker) error{ OutOfMemory, Broken }!void {
        const p = &w.page;
        try p.init(w.opt, .{ .ctx = w, .console = Out.console, .title = Out.words, .go = Out.go, .fetch = Out.fetch, .cancel = Out.cancel, .cursor = Out.cursor, .dialog = Out.dialog, .copy = Out.clip, .download = Out.download, .pick = Out.files, .keep = Out.keep, .cookie = Out.cookie, .print = Out.print, .wall = Out.wall, .mono = Out.mono, .random = Out.random, .offset = Out.offset, .stopping = Out.stopping, .socket = Out.socket });
        w.made = true;
        p.boss = w;
        for (w.fonts[0..w.n_fonts]) |f| p.addFont(f);
        const mark = p.work.used;
        defer p.work.used = mark;
        const b = try p.work.alloc(u8, w.url.len * 6 + 100);
        var n: usize = 0;
        const parts = [_][]const u8{ if (w.module) "<script type=module src=\"" else "<script src=\"", w.url, "\"></script>" };
        for (parts, 0..) |s, i| for (s) |c| {
            const q: []const u8 = if (i != 1) (&c)[0..1] else switch (c) {
                '"' => "&quot;",
                '&' => "&amp;",
                else => (&c)[0..1],
            };
            @memcpy(b[n..][0..q.len], q);
            n += q.len;
        };
        try p.load(b[0..n], w.url);
    }
    pub fn say(w: *Worker, note: Up) void {
        w.out.put(note) catch {
            w.host.console(w.host.ctx, .@"error", "A worker says more than its page takes, and was ended.");
            w.ending.store(true, .release);
        };
        if (w.alone) if (w.host.news) |f| f(w.host.ctx);
    }
    /// Asks for a script and waits until it is there; good until the page's
    /// work memory is given back. null: the worker ends, or nobody can say.
    pub fn bring(w: *Worker, url: []const u8) ?page.Page.Answer {
        const p = &w.page;
        const id = p.next_id;
        p.next_id += 1;
        w.say(.{ .ask = .{ .id = id, .what = .script, .url = url } });
        w.again = true;
        while (!w.ending.load(.acquire)) {
            if (!w.alone) w.boss.serve(w);
            if (w.pick(id)) |a| return a;
            if (!w.alone) return null;
            _ = w.host.worker.?(w.host.ctx, w, .{ .rest = 1000 });
        }
        return null;
    }
    /// An answer ahead of its turn.
    fn pick(w: *Worker, id: u32) ?page.Page.Answer {
        w.in.lock.take();
        defer w.in.lock.give();
        var it = w.in.first[w.in.in];
        while (it) |n| : (it = n.next) if (n.note == .answer and n.note.answer.id == id) {
            const a = dupe(&w.page.work, n.note.answer) catch return null;
            n.note.answer.id = 0;
            return a;
        };
        return null;
    }

    const Out = struct {
        fn of(ctx: ?*anyopaque) *Worker {
            return @ptrCast(@alignCast(ctx.?));
        }
        fn console(ctx: ?*anyopaque, level: page.Level, s: []const u8) void {
            const h = &of(ctx).host;
            h.console(h.ctx, level, s);
        }
        fn fetch(ctx: ?*anyopaque, r: page.Request) void {
            of(ctx).say(.{ .ask = r });
        }
        fn cancel(ctx: ?*anyopaque, id: u32) void {
            of(ctx).say(.{ .drop = id });
        }
        fn socket(ctx: ?*anyopaque, c: page.SocketCall) void {
            of(ctx).say(.{ .socket = c });
        }
        fn wall(ctx: ?*anyopaque) f64 {
            const h = &of(ctx).host;
            return h.wall(h.ctx);
        }
        fn mono(ctx: ?*anyopaque) f64 {
            const h = &of(ctx).host;
            return h.mono(h.ctx);
        }
        fn random(ctx: ?*anyopaque) u64 {
            const h = &of(ctx).host;
            return h.random(h.ctx);
        }
        fn offset(ctx: ?*anyopaque, ms: f64) i32 {
            const h = &of(ctx).host;
            return h.offset(h.ctx, ms);
        }
        fn stopping(ctx: ?*anyopaque) bool {
            return of(ctx).ending.load(.acquire);
        }
        // A worker has no window and nothing of the person's.
        fn words(_: ?*anyopaque, _: []const u8) void {}
        fn go(_: ?*anyopaque, _: []const u8, _: page.Go, _: []const u8) void {}
        fn cursor(_: ?*anyopaque, _: @import("style.sig").Cursor) void {}
        fn dialog(_: ?*anyopaque, _: page.Dialog, _: []const u8, _: []const u8, _: []u8) ?[]const u8 {
            return null;
        }
        fn clip(_: ?*anyopaque, _: u32, _: []const u8) void {}
        fn download(_: ?*anyopaque, _: []const u8, _: []const u8, _: []const u8) void {}
        fn files(_: ?*anyopaque, _: bool, _: []const u8) void {}
        fn keep(_: ?*anyopaque, _: []const u8, _: bool, _: []const u8) void {}
        fn cookie(_: ?*anyopaque, _: []const u8, _: []const u8) void {}
        fn print(_: ?*anyopaque) void {}
    };
};
